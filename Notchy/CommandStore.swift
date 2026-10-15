import AppKit
import Foundation
import CryptoKit

// Mutable state is confined to the serial I/O queue.
nonisolated final class CommandStore: @unchecked Sendable {
    static let shared = CommandStore()
    private static let maxCachedDirectories = 32
    private static let maxCachedBytes = 8 * 1024 * 1024
    private let privacy: PrivacyPreferences
    private var privacyEpoch: UUID
    private var privacyObserver: NSObjectProtocol?
    private let historyReader: (URL) throws -> Data
    private let fileReader: (URL) throws -> Data
    private let baseDir: URL
    private let historyURL: URL
    private let runID = UUID().uuidString
    private let queue = DispatchQueue(label: "com.notchly.CommandStore")
    private var storageReady = false
    private var cache: [String: CommandFile] = [:]
    private var cacheAccessOrder: [String] = []
    private var pendingSaves: [String: CommandFile] = [:]
    private var saveTimer: DispatchSourceTimer?
    private var zshHistory: [StoredCommand]?
    private var historyImportIssue: FileAccessIssue?
    private var terminateObserver: NSObjectProtocol?

    init(baseDir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".notchly/commands"),
         historyURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zsh_history"),
         privacy: PrivacyPreferences = .shared,
         historyReader: @escaping (URL) throws -> Data = {
             try BoundedFileIO.read(at: $0, maxBytes: CommandRetention.maxHistoryBytes, tail: true, discardLeadingLine: true)
         },
         fileReader: @escaping (URL) throws -> Data = { try BoundedFileIO.read(at: $0, maxBytes: CommandRetention.maxFileBytes, privateFile: true) }) {
        self.baseDir = baseDir
        self.historyURL = historyURL
        self.fileReader = fileReader
        self.historyReader = historyReader
        self.privacy = privacy
        self.privacyEpoch = privacy.snapshot.commandEpoch
        privacyObserver = NotificationCenter.default.addObserver(forName: .notchlyPrivacyChanged, object: privacy, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.synchronizePrivacy() }
        }
        queue.async { [self] in
            storageReady = (try? BoundedFileIO.prepareDirectory(baseDir)) != nil
            guard storageReady else { return }
            StaleFilePruner.prune(in: baseDir, olderThan: Date().addingTimeInterval(-90 * 24 * 3600))
        }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.flushSync() }
    }

    deinit {
        saveTimer?.cancel()
        if let token = terminateObserver { NotificationCenter.default.removeObserver(token) }
        if let token = privacyObserver { NotificationCenter.default.removeObserver(token) }
    }

    func flushSync() { queue.sync { drainPendingSaves() } }

    func commands(for directory: String) async -> [StoredCommand] {
        let epoch = privacy.snapshot.commandEpoch
        return await withCheckedContinuation { continuation in
            queue.async {
                self.synchronizePrivacy()
                guard epoch == self.privacyEpoch, !self.privacy.snapshot.isErasing else { continuation.resume(returning: []); return }
                let directory = URL(fileURLWithPath: directory).standardizedFileURL.path
                let commands = self.file(for: directory).commands
                continuation.resume(returning: self.privacy.snapshot.commandEpoch == epoch ? commands : [])
            }
        }
    }

    func prefetch(_ directory: String) {
        queue.async { [weak self] in
            let directory = URL(fileURLWithPath: directory).standardizedFileURL.path
            self?.synchronizePrivacy()
            guard let self, !self.privacy.snapshot.isErasing else { return }
            _ = self.file(for: directory)
        }
    }

    func recordCommand(_ command: String, in directory: String) {
        let policy = privacy.snapshot
        guard policy.values.commands, CommandRetention.accepts(command) else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.synchronizePrivacy()
            guard policy.commandEpoch == self.privacyEpoch else { return }
            let directory = URL(fileURLWithPath: directory).standardizedFileURL.path
            var file = self.file(for: directory)
            guard self.privacy.snapshot.commandEpoch == policy.commandEpoch else { return }
            if let index = file.commands.firstIndex(where: { $0.text == command }) {
                if file.commands[index].count < Int.max { file.commands[index].count += 1 }
                file.commands[index].lastUsed = Date()
            } else {
                file.commands.append(StoredCommand(text: command, count: 1, lastUsed: Date()))
            }
            file.commands = CommandRetention.trim(file.commands)
            self.updateCache(directory: directory, file: file)
            self.scheduleSave(file, for: directory)
        }
    }

    func deleteCommand(_ command: String, in directory: String) {
        let epoch = privacy.snapshot.commandEpoch
        queue.async { [weak self] in
            guard let self else { return }
            let directory = URL(fileURLWithPath: directory).standardizedFileURL.path
            self.synchronizePrivacy()
            guard epoch == self.privacyEpoch else { return }
            var file = self.file(for: directory)
            guard self.privacy.snapshot.commandEpoch == epoch else { return }
            file.commands.removeAll { $0.text == command }
            self.updateCache(directory: directory, file: file)
            self.scheduleSave(file, for: directory)
        }
    }

    func importHistoryIfNeeded(for directory: String, retry: Bool = false) {
        let policy = privacy.snapshot
        guard policy.values.zshImport else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.synchronizePrivacy()
            guard policy.commandEpoch == self.privacyEpoch, retry || self.historyImportIssue == nil else { return }
            let directory = URL(fileURLWithPath: directory).standardizedFileURL.path
            var file = self.file(for: directory)
            guard retry || file.seededRunID != self.runID else { return }
            if self.zshHistory == nil {
                let data: Data
                do { data = try self.historyReader(self.historyURL) }
                catch {
                    guard self.privacy.snapshot.commandEpoch == policy.commandEpoch else { return }
                    self.historyImportIssue = FileAccessIssue.from(error, operation: .zshImport, url: self.historyURL)
                    self.notifyImportChanged()
                    return
                }
                guard self.privacy.snapshot.commandEpoch == policy.commandEpoch else { return }
                self.historyImportIssue = nil
                self.notifyImportChanged()
                self.zshHistory = CommandRetention.history(data)
            }
            guard self.privacy.snapshot.commandEpoch == policy.commandEpoch else { return }
            var seen = Set(file.commands.map(\.text))
            let wasEmpty = file.commands.isEmpty
            for command in self.zshHistory ?? [] where seen.insert(command.text).inserted {
                file.commands.append(command)
            }
            if wasEmpty {
                for text in Self.defaultCommands where seen.insert(text).inserted {
                    file.commands.append(StoredCommand(text: text, count: 1, lastUsed: .distantPast))
                }
            }
            file.commands = CommandRetention.trim(file.commands)
            file.seededRunID = self.runID
            self.updateCache(directory: directory, file: file)
            self.scheduleSave(file, for: directory)
        }
    }

    private func file(for directory: String) -> CommandFile {
        guard storageReady else { return CommandFile(commands: []) }
        let epoch = privacyEpoch
        if let cached = cache[directory] { touchCache(directory); return cached }
        if let pending = pendingSaves[directory] { updateCache(directory: directory, file: pending); return pending }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = (try? fileReader(filePath(for: directory)))
            .flatMap { try? decoder.decode(CommandFile.self, from: $0) }
        guard privacy.snapshot.commandEpoch == epoch else { return CommandFile(commands: []) }
        var file = loaded ?? CommandFile(commands: [])
        file.commands = CommandRetention.limit(file.commands)
        updateCache(directory: directory, file: file)
        if let loaded, loaded.commands != file.commands, privacy.snapshot.values.commands || privacy.snapshot.values.zshImport {
            scheduleSave(file, for: directory)
        }
        return file
    }

    private func updateCache(directory: String, file: CommandFile) {
        cache[directory] = file
        touchCache(directory)
        while cacheAccessOrder.count > Self.maxCachedDirectories || cache.values.reduce(0, { $0 + weight($1) }) > Self.maxCachedBytes {
            cache.removeValue(forKey: cacheAccessOrder.removeFirst())
        }
    }

    private func touchCache(_ directory: String) {
        cacheAccessOrder.removeAll { $0 == directory }
        cacheAccessOrder.append(directory)
    }

    private func scheduleSave(_ file: CommandFile, for directory: String) {
        guard privacy.snapshot.commandEpoch == privacyEpoch else { return }
        if pendingSaves[directory] == nil, pendingSaves.count >= Self.maxCachedDirectories,
           let oldest = pendingSaves.keys.sorted().first, let snapshot = pendingSaves.removeValue(forKey: oldest) {
            save(snapshot, for: oldest)
        }
        pendingSaves[directory] = file
        while pendingSaves.values.reduce(0, { $0 + weight($1) }) > Self.maxCachedBytes,
              let oldest = pendingSaves.keys.sorted().first, let snapshot = pendingSaves.removeValue(forKey: oldest) {
            save(snapshot, for: oldest)
        }
        guard saveTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1)
        timer.setEventHandler { [weak self] in self?.drainPendingSaves() }
        timer.resume()
        saveTimer = timer
    }

    private func drainPendingSaves() {
        saveTimer?.cancel()
        saveTimer = nil
        for (directory, file) in pendingSaves { save(file, for: directory) }
        pendingSaves.removeAll()
    }

    private func save(_ file: CommandFile, for directory: String) {
        guard privacy.snapshot.commandEpoch == privacyEpoch else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var bounded = file
        bounded.commands = CommandRetention.trim(file.commands)
        guard let data = try? encoder.encode(bounded), data.count <= CommandRetention.maxFileBytes else { return }
        guard privacy.snapshot.commandEpoch == privacyEpoch else { return }
        try? BoundedFileIO.writePrivate(data, to: filePath(for: directory))
    }

    private func filePath(for directory: String) -> URL {
        let canonical = URL(fileURLWithPath: directory).standardizedFileURL.path
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return baseDir.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined() + ".json")
    }

    func importIssue() async -> FileAccessIssue? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.synchronizePrivacy()
                continuation.resume(returning: self.privacy.snapshot.values.zshImport ? self.historyImportIssue : nil)
            }
        }
    }

    private func notifyImportChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .notchlyHistoryImportChanged, object: self)
        }
    }

    private func synchronizePrivacy() {
        let epoch = privacy.snapshot.commandEpoch
        guard epoch != privacyEpoch else { return }
        discardCachedData()
        privacyEpoch = epoch
    }

    private func discardCachedData() {
        saveTimer?.cancel()
        saveTimer = nil
        pendingSaves.removeAll()
        cache.removeAll()
        cacheAccessOrder.removeAll()
        zshHistory = nil
        historyImportIssue = nil
    }

    func eraseStoredData() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.discardCachedData()
                self.privacyEpoch = self.privacy.snapshot.commandEpoch
                continuation.resume(with: Result { try PrivacyDataDeletion.erase(in: self.baseDir, scope: .commands) })
            }
        }
    }

    private func weight(_ file: CommandFile) -> Int {
        file.commands.reduce(0) { $0 + $1.text.utf8.count + 64 }
    }

    func cacheCounts() async -> (directories: Int, pending: Int, bytes: Int) {
        await withCheckedContinuation { continuation in
            queue.async { self.synchronizePrivacy(); continuation.resume(returning: (self.cache.count, self.pendingSaves.count, self.cache.values.reduce(0, { $0 + self.weight($1) }))) }
        }
    }

    private static let defaultCommands: [String] = [
        // Git
        "git status",
        "git add .",
        "git add -A",
        "git commit -m \"\"",
        "git commit --amend",
        "git push",
        "git push origin main",
        "git push origin master",
        "git push --force-with-lease",
        "git pull",
        "git pull --rebase",
        "git fetch",
        "git fetch --all",
        "git checkout -b ",
        "git checkout main",
        "git checkout master",
        "git checkout develop",
        "git branch",
        "git branch -a",
        "git branch -d ",
        "git merge ",
        "git rebase main",
        "git rebase -i HEAD~",
        "git log --oneline",
        "git log --oneline -20",
        "git log --graph --oneline --all",
        "git diff",
        "git diff --staged",
        "git diff --cached",
        "git stash",
        "git stash pop",
        "git stash list",
        "git stash drop",
        "git reset HEAD~1",
        "git reset --soft HEAD~1",
        "git reset --hard HEAD~1",
        "git cherry-pick ",
        "git tag ",
        "git tag -a ",
        "git remote -v",
        "git clean -fd",
        "git bisect start",
        "git reflog",
        "git blame ",
        "git show ",
        "git rev-parse HEAD",

        // npm
        "npm install",
        "npm install --save-dev ",
        "npm run dev",
        "npm run build",
        "npm run start",
        "npm run test",
        "npm run lint",
        "npm run lint:fix",
        "npm run format",
        "npm run preview",
        "npm run serve",
        "npm run watch",
        "npm run clean",
        "npm run deploy",
        "npm run storybook",
        "npm run e2e",
        "npm run typecheck",
        "npm run generate",
        "npm run db:migrate",
        "npm run db:seed",
        "npm run db:push",
        "npm run db:studio",
        "npm run prisma:generate",
        "npm ci",
        "npm outdated",
        "npm audit",
        "npm audit fix",
        "npm update",
        "npm cache clean --force",
        "npm list --depth=0",
        "npm init -y",
        "npm run coverage",

        // npx
        "npx create-react-app ",
        "npx create-next-app@latest ",
        "npx prisma migrate dev",
        "npx prisma db push",
        "npx prisma studio",
        "npx prisma generate",
        "npx tsc --noEmit",
        "npx eslint . --fix",
        "npx prettier --write .",
        "npx jest --watch",
        "npx vitest",
        "npx playwright test",
        "npx cypress open",
        "npx tailwindcss init",
        "npx expo start",
        "npx expo run:ios",
        "npx expo run:android",
        "npx react-native run-ios",
        "npx react-native run-android",

        // yarn
        "yarn install",
        "yarn dev",
        "yarn build",
        "yarn start",
        "yarn test",
        "yarn lint",
        "yarn lint:fix",
        "yarn format",
        "yarn add ",
        "yarn add -D ",
        "yarn remove ",
        "yarn upgrade",
        "yarn ios",
        "yarn android",
        "yarn storybook",
        "yarn typecheck",
        "yarn clean",
        "yarn cache clean",

        // pnpm
        "pnpm install",
        "pnpm dev",
        "pnpm build",
        "pnpm start",
        "pnpm test",
        "pnpm lint",
        "pnpm add ",
        "pnpm add -D ",
        "pnpm remove ",
        "pnpm run ",
        "pnpm dlx ",
        "pnpm store prune",

        // bun
        "bun install",
        "bun dev",
        "bun run dev",
        "bun run build",
        "bun run start",
        "bun run test",
        "bun add ",
        "bun add -d ",
        "bun remove ",
        "bun upgrade",
        "bun init",
        "bun create ",

        // Python
        "python manage.py runserver",
        "python manage.py migrate",
        "python manage.py makemigrations",
        "python manage.py createsuperuser",
        "python manage.py shell",
        "python manage.py test",
        "python manage.py collectstatic",
        "python -m pytest",
        "python -m pytest -v",
        "python -m pytest --cov",
        "python -m venv venv",
        "python -m pip install -r requirements.txt",
        "python -m pip freeze > requirements.txt",
        "python -m http.server",
        "python3 -m venv venv",
        "pip install -r requirements.txt",
        "pip install ",
        "pip freeze > requirements.txt",
        "pip list",
        "pip install --upgrade pip",
        "source venv/bin/activate",
        "deactivate",
        "uvicorn main:app --reload",
        "gunicorn app:app",
        "flask run",
        "flask db upgrade",
        "flask db migrate",
        "poetry install",
        "poetry add ",
        "poetry run ",
        "poetry shell",
        "poetry update",
        "poetry lock",
        "pytest",
        "pytest -v",
        "pytest -x",
        "pytest --cov",
        "pytest -k ",
        "black .",
        "isort .",
        "flake8 .",
        "mypy .",
        "ruff check .",
        "ruff check --fix .",

        // Ruby / Rails
        "bundle install",
        "bundle exec ",
        "bundle update",
        "rails server",
        "rails console",
        "rails db:migrate",
        "rails db:seed",
        "rails db:create",
        "rails db:drop",
        "rails db:reset",
        "rails generate ",
        "rails routes",
        "rails test",
        "rake ",
        "gem install ",
        "rspec",
        "rubocop",
        "rubocop -A",

        // Go
        "go build",
        "go build ./...",
        "go run .",
        "go run main.go",
        "go test ./...",
        "go test -v ./...",
        "go test -race ./...",
        "go test -cover ./...",
        "go test -bench .",
        "go mod init ",
        "go mod tidy",
        "go mod download",
        "go mod vendor",
        "go get ",
        "go fmt ./...",
        "go vet ./...",
        "go generate ./...",
        "go install ",
        "golangci-lint run",
        "air",

        // Rust
        "cargo build",
        "cargo build --release",
        "cargo run",
        "cargo run --release",
        "cargo test",
        "cargo test -- --nocapture",
        "cargo bench",
        "cargo check",
        "cargo clippy",
        "cargo clippy -- -W clippy::all",
        "cargo fmt",
        "cargo doc --open",
        "cargo add ",
        "cargo remove ",
        "cargo update",
        "cargo clean",
        "cargo init ",
        "cargo new ",
        "cargo publish",
        "rustup update",

        // Java / Kotlin / JVM
        "mvn clean install",
        "mvn clean package",
        "mvn test",
        "mvn spring-boot:run",
        "mvn compile",
        "mvn dependency:tree",
        "gradle build",
        "gradle run",
        "gradle test",
        "gradle clean",
        "gradle bootRun",
        "./gradlew build",
        "./gradlew run",
        "./gradlew test",
        "./gradlew clean",
        "./gradlew bootRun",

        // PHP / Laravel
        "php artisan serve",
        "php artisan migrate",
        "php artisan migrate:fresh --seed",
        "php artisan make:model ",
        "php artisan make:controller ",
        "php artisan make:migration ",
        "php artisan tinker",
        "php artisan cache:clear",
        "php artisan config:clear",
        "php artisan route:list",
        "php artisan queue:work",
        "php artisan test",
        "php artisan db:seed",
        "php artisan key:generate",
        "php artisan storage:link",
        "php artisan schedule:run",
        "php artisan optimize",
        "composer install",
        "composer update",
        "composer require ",
        "composer dump-autoload",
        "composer test",
        "phpunit",
        "php -S localhost:8000",

        // Docker
        "docker build -t ",
        "docker build .",
        "docker run ",
        "docker run -it ",
        "docker run -d -p ",
        "docker ps",
        "docker ps -a",
        "docker images",
        "docker stop ",
        "docker rm ",
        "docker rmi ",
        "docker logs ",
        "docker logs -f ",
        "docker exec -it ",
        "docker pull ",
        "docker push ",
        "docker system prune",
        "docker system prune -a",
        "docker volume ls",
        "docker volume prune",
        "docker network ls",
        "docker inspect ",
        "docker-compose up",
        "docker-compose up -d",
        "docker-compose up --build",
        "docker-compose down",
        "docker-compose down -v",
        "docker-compose logs -f",
        "docker-compose ps",
        "docker-compose exec ",
        "docker-compose build",
        "docker-compose restart",
        "docker compose up",
        "docker compose up -d",
        "docker compose up --build",
        "docker compose down",
        "docker compose down -v",
        "docker compose logs -f",
        "docker compose ps",
        "docker compose exec ",
        "docker compose build",

        // Kubernetes
        "kubectl get pods",
        "kubectl get pods -A",
        "kubectl get services",
        "kubectl get deployments",
        "kubectl get nodes",
        "kubectl get namespaces",
        "kubectl get all",
        "kubectl get ingress",
        "kubectl describe pod ",
        "kubectl describe service ",
        "kubectl logs ",
        "kubectl logs -f ",
        "kubectl exec -it ",
        "kubectl apply -f ",
        "kubectl delete -f ",
        "kubectl port-forward ",
        "kubectl rollout restart ",
        "kubectl rollout status ",
        "kubectl scale ",
        "kubectl top pods",
        "kubectl top nodes",
        "kubectl config get-contexts",
        "kubectl config use-context ",

        // Terraform
        "terraform init",
        "terraform plan",
        "terraform apply",
        "terraform apply -auto-approve",
        "terraform destroy",
        "terraform fmt",
        "terraform validate",
        "terraform output",
        "terraform state list",
        "terraform import ",
        "terraform workspace list",
        "terraform workspace select ",

        // AWS CLI
        "aws s3 ls",
        "aws s3 cp ",
        "aws s3 sync ",
        "aws ec2 describe-instances",
        "aws ecs list-services",
        "aws lambda list-functions",
        "aws cloudformation deploy ",
        "aws sts get-caller-identity",
        "aws configure",
        "aws logs tail ",
        "aws ssm start-session --target ",

        // macOS / Xcode / Swift
        "xcodebuild -project ",
        "xcodebuild -workspace ",
        "xcodebuild clean build",
        "xcodebuild -scheme ",
        "xcodebuild test",
        "swift build",
        "swift run",
        "swift test",
        "swift package init",
        "swift package update",
        "swift package resolve",
        "swift format ",
        "swiftlint",
        "swiftlint --fix",
        "pod install",
        "pod update",
        "pod repo update",
        "xcode-select --install",
        "xcrun simctl list",
        "xcrun simctl boot ",
        "open -a Simulator",
        "open *.xcworkspace",
        "open *.xcodeproj",

        // System / Shell
        "ls -la",
        "ls -lah",
        "ls -R",
        "cat ",
        "less ",
        "head -n 20 ",
        "tail -f ",
        "tail -n 100 ",
        "grep -r \"\" .",
        "grep -rn \"\" .",
        "grep -ri \"\" .",
        "find . -name \"\"",
        "find . -type f -name \"\"",
        "find . -type d -name \"\"",
        "wc -l ",
        "du -sh *",
        "du -sh .",
        "df -h",
        "top",
        "htop",
        "ps aux",
        "ps aux | grep ",
        "kill -9 ",
        "killall ",
        "lsof -i :",
        "lsof -i :3000",
        "lsof -i :8080",
        "netstat -an | grep LISTEN",
        "curl -X GET ",
        "curl -X POST ",
        "curl -s ",
        "curl -I ",
        "wget ",
        "ssh ",
        "scp ",
        "rsync -avz ",
        "chmod +x ",
        "chmod 755 ",
        "chmod 644 ",
        "chown ",
        "ln -s ",
        "tar -czf ",
        "tar -xzf ",
        "zip -r ",
        "unzip ",
        "which ",
        "whereis ",
        "whoami",
        "hostname",
        "ifconfig",
        "ping ",
        "traceroute ",
        "dig ",
        "nslookup ",
        "env | grep ",
        "export ",
        "echo $PATH",
        "echo $HOME",
        "source ~/.zshrc",
        "source ~/.bashrc",
        "history | grep ",
        "xargs ",
        "sed -i '' ",
        "awk '{print $1}' ",
        "sort ",
        "sort -u ",
        "uniq ",
        "tee ",
        "watch ",
        "time ",
        "open .",
        "open -a \"Visual Studio Code\" .",
        "code .",
        "subl .",
        "vim ",
        "nano ",

        // Homebrew
        "brew install ",
        "brew uninstall ",
        "brew update",
        "brew upgrade",
        "brew list",
        "brew search ",
        "brew info ",
        "brew services list",
        "brew services start ",
        "brew services stop ",
        "brew services restart ",
        "brew doctor",
        "brew cleanup",
        "brew tap ",
        "brew cask install ",

        // Database
        "psql ",
        "psql -U postgres",
        "pg_dump ",
        "pg_restore ",
        "mysql -u root -p",
        "mysqldump ",
        "mongosh",
        "mongo",
        "redis-cli",
        "redis-cli ping",
        "redis-server",
        "sqlite3 ",

        // Elixir / Phoenix
        "mix phx.server",
        "mix deps.get",
        "mix ecto.migrate",
        "mix ecto.create",
        "mix ecto.reset",
        "mix test",
        "mix format",
        "mix compile",
        "iex -S mix",
        "iex -S mix phx.server",

        // .NET / C#
        "dotnet run",
        "dotnet build",
        "dotnet test",
        "dotnet watch run",
        "dotnet ef migrations add ",
        "dotnet ef database update",
        "dotnet restore",
        "dotnet publish",
        "dotnet new ",
        "dotnet add package ",

        // Deno
        "deno run ",
        "deno task dev",
        "deno task build",
        "deno task start",
        "deno test",
        "deno fmt",
        "deno lint",
        "deno compile ",

        // Claude Code — CLI
        "claude",
        "claude --help",
        "claude --version",
        "claude --resume",
        "claude --continue",
        "claude --verbose",
        "claude --model opus",
        "claude --model sonnet",
        "claude --model claude-opus-4-6",
        "claude --model claude-sonnet-4-6",
        "claude --model claude-haiku-4-5-20251001",
        "claude --effort max",
        "claude --effort high",
        "claude --effort medium",
        "claude --effort low",
        "claude --permission-mode auto",
        "claude --permission-mode plan",
        "claude --permission-mode default",
        "claude --permission-mode bypassPermissions",
        "claude --permission-mode acceptEdits",
        "claude --dangerously-skip-permissions",
        "claude --allow-dangerously-skip-permissions",
        "claude --allowed-tools ",
        "claude --disallowed-tools ",
        "claude --tools ",
        "claude --chrome",
        "claude --no-chrome",
        "claude --bare",
        "claude --debug",
        "claude --debug-file ",
        "claude --worktree",
        "claude --ide",
        "claude --add-dir ",
        "claude --system-prompt \"\"",
        "claude --append-system-prompt \"\"",
        "claude --mcp-config ",
        "claude --name \"\"",
        "claude --from-pr ",
        "claude --fork-session --resume",
        "claude --max-budget-usd ",
        // Claude Code — print mode
        "claude -p \"\"",
        "claude -p \"\" --output-format json",
        "claude -p \"\" --output-format text",
        "claude -p \"\" --output-format stream-json",
        "claude -p \"\" --model opus",
        "claude -p \"\" --model sonnet",
        "claude -p \"\" --verbose",
        "claude -p \"\" --json-schema ",
        "claude -p \"\" --max-budget-usd ",
        "claude -p \"\" --fallback-model sonnet",
        "cat file | claude -p \"\"",
        "git diff | claude -p \"review this diff\"",
        "claude -p \"explain this codebase\"",
        "claude -p \"find bugs in this code\"",
        "claude -p \"write tests for this file\"",
        "claude -p \"refactor this function\"",
        // Claude Code — subcommands
        "claude update",
        "claude doctor",
        "claude auth",
        "claude setup-token",
        "claude install",
        "claude agents",
        "claude mcp list",
        "claude mcp add ",
        "claude mcp remove ",
        "claude mcp serve",
        "claude plugin list",
        "claude auto-mode",
        "claude auto-mode config",
        "claude auto-mode defaults",
        "claude auto-mode critique",

        // opencode (flags verified against `opencode --help`, v1.18.x)
        "opencode",
        "opencode --continue",
        "opencode -c",
        "opencode --continue --fork",
        "opencode --session ",
        "opencode --model provider/model",
        "opencode -m provider/model",
        "opencode --agent ",
        "opencode --prompt \"\"",
        "opencode --auto",
        "opencode --mini",
        "opencode run \"\"",
        "opencode run \"\" --model provider/model",
        "opencode serve",
        "opencode web",
        "opencode attach ",
        "opencode models",
        "opencode providers",
        "opencode agent",
        "opencode mcp",
        "opencode github",
        "opencode stats",
        "opencode export",
        "opencode import ",
        "opencode upgrade",

        // Misc dev tools
        "make",
        "make build",
        "make test",
        "make clean",
        "make install",
        "make run",
        "cmake .",
        "cmake --build .",
        "nginx -t",
        "nginx -s reload",
        "systemctl status ",
        "systemctl restart ",
        "journalctl -u ",
        "journalctl -f",
        "pm2 list",
        "pm2 start ",
        "pm2 restart all",
        "pm2 logs",
        "pm2 monit",
        "vercel",
        "vercel --prod",
        "netlify deploy",
        "netlify deploy --prod",
        "fly deploy",
        "fly logs",
        "heroku logs --tail",
        "heroku run ",
        "gh pr create",
        "gh pr list",
        "gh pr checkout ",
        "gh pr view",
        "gh issue list",
        "gh issue create",
        "gh repo clone ",
        "gh run list",
        "gh run watch",
    ]

}
