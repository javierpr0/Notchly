import Foundation
import SwiftUI

enum AppLanguage: String, CaseIterable {
    case english = "en"
    case spanish = "es"

    var displayName: String {
        switch self {
        case .english: return "English"
        case .spanish: return "Español"
        }
    }
}

@Observable
@MainActor
final class L10n {
    static let shared = L10n()

    private static let languageKey = "appLanguage"

    var language: AppLanguage {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: Self.languageKey)
            UserDefaults.standard.set([language.rawValue], forKey: "AppleLanguages")
        }
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.languageKey) ?? "en"
        language = AppLanguage(rawValue: saved) ?? .english
    }

    private var isSpanish: Bool { language == .spanish }

    var locale: Locale { Locale(identifier: language.rawValue) }

    func date(_ value: Date, date: Date.FormatStyle.DateStyle, time: Date.FormatStyle.TimeStyle) -> String {
        value.formatted(Date.FormatStyle(date: date, time: time, locale: locale))
    }

    // MARK: - AppDelegate / Status Menu

    var showInNotch: String { isSpanish ? "Mostrar en notch..." : "Show in notch..." }
    var viewAction: String { isSpanish ? "Ver" : "View" }
    var processStopTitle: String { isSpanish ? "Procesos activos" : "Running processes" }
    var processStopMessage: String { isSpanish ? "Esta acción detendrá los procesos siguientes:" : "This action will stop the following processes:" }
    var processStopUnknown: String { isSpanish ? "No se pudieron comprobar los procesos de una terminal. No se ha detenido nada. Vuelve a intentarlo." : "Could not inspect a terminal's processes. Nothing was stopped. Try again." }
    var processStopChanged: String { isSpanish ? "Los procesos han cambiado. No se ha detenido nada. Vuelve a intentarlo." : "The processes changed. Nothing was stopped. Try again." }
    var processStopWorktree: String { isSpanish ? "Detén los procesos de esta sesión antes de eliminar el worktree." : "Stop this session's processes before deleting its worktree." }
    var stopProcesses: String { isSpanish ? "Detener y continuar" : "Stop and continue" }
    var reviewInput: String { isSpanish ? "Revisar solicitud" : "Review request" }
    var newSession: String { isSpanish ? "Nueva sesión" : "New Session" }
    var checkpoint: String { isSpanish ? "Punto de control" : "Checkpoint" }
    var save: String { isSpanish ? "Guardar..." : "Save..." }
    var restoreFrom: String { isSpanish ? "Restaurar de…" : "Restore from…" }
    var checkForUpdates: String { isSpanish ? "Buscar actualizaciones…" : "Check for Updates…" }
    var quitNotchly: String { isSpanish ? "Salir de Notchly" : "Quit Notchly" }

    // MARK: - Panel Content

    var unpinPanel: String { isSpanish ? "Desanclar panel" : "Unpin panel" }
    var pinPanelOpen: String { isSpanish ? "Anclar panel" : "Pin panel open" }
    var privacyTitle: String { isSpanish ? "Privacidad del historial" : "History Privacy" }
    var privacyOutput: String { isSpanish ? "Guardar salida del terminal" : "Save terminal output" }
    var privacyCommands: String { isSpanish ? "Recordar comandos ejecutados" : "Remember executed commands" }
    var privacyZsh: String { isSpanish ? "Importar ~/.zsh_history" : "Import ~/.zsh_history" }
    var privacyCaptureHint: String { isSpanish ? "Desactivar detiene la captura y descarta escrituras pendientes. Los datos anteriores se conservan hasta borrarlos. Importar zsh copia comandos a las carpetas usadas en Notchly y puede incluir información sensible." : "Disabling capture discards pending writes. Existing data is kept until you erase it. Importing zsh copies commands to folders used in Notchly and may include sensitive information." }
    var privacyEraseHistory: String { isSpanish ? "Borrar historial y comandos…" : "Erase history and commands…" }
    var privacyEraseHistoryHint: String { isSpanish ? "Elimina logs y comandos guardados por Notchly, vacía sus cachés y desactiva los tres controles. Conserva sesiones, tareas de la cola, respaldos, salida visible del terminal y ~/.zsh_history." : "Deletes Notchly logs and saved commands, clears their caches and disables all three controls. Keeps sessions, queued tasks, recovery backups, visible terminal output and ~/.zsh_history." }
    var privacyEraseBackups: String { isSpanish ? "Borrar respaldos de recuperación…" : "Erase recovery backups…" }
    var privacyEraseBackupsHint: String { isSpanish ? "Los respaldos pueden contener prompts y datos recuperables. Se conservan hasta que confirmes su borrado por separado." : "Backups may contain prompts and recoverable data. They are kept until you separately confirm deletion." }
    var privacyEraseBackupsConfirmation: String { isSpanish ? "Se eliminarán los respaldos de sesiones dañadas y de recuperación de colas de Notchly. Las sesiones y tareas actuales se conservarán." : "Delete Notchly corrupt-session and queue recovery backups. Current sessions and tasks will be kept." }
    var privacyDelete: String { isSpanish ? "Borrar" : "Delete" }
    var privacyClose: String { isSpanish ? "Cerrar" : "Close" }
    var privacyHistoryErased: String { isSpanish ? "Historial y comandos borrados. Captura e importación desactivadas." : "History and commands erased. Capture and import disabled." }
    var privacyBackupsErased: String { isSpanish ? "Respaldos de recuperación borrados." : "Recovery backups erased." }
    var privacyEraseFailed: String { isSpanish ? "No se pudieron borrar todos los archivos. Revisa los permisos e inténtalo de nuevo." : "Some files could not be deleted. Check permissions and try again." }

    var settings: String { isSpanish ? "Ajustes" : "Settings" }
    var queueTitle: String { isSpanish ? "Cola de tareas" : "Task queue" }
    var queuePromptPlaceholder: String { isSpanish ? "Prompt para el agente" : "Prompt for agent" }
    var queueAddTask: String { isSpanish ? "Añadir tarea" : "Add task" }
    var queueEmptyHint: String { isSpanish ? "Añade prompts para ejecutarlos uno a uno cuando el agente esté disponible." : "Add prompts to run them one at a time when the agent is ready." }
    var queueCancelRunning: String { isSpanish ? "Cancelar tarea actual" : "Cancel current task" }
    var queueNeedsAgent: String { isSpanish ? "Inicia Claude u OpenCode desde Notchly para usar la cola." : "Start Claude or OpenCode from Notchly to use the queue." }

    var queuePromptTooLarge: String { isSpanish ? "El prompt supera 64 KiB. Se conserva el borrador." : "The prompt exceeds 64 KiB. Your draft is preserved." }
    var queuePendingLimit: String { isSpanish ? "La cola ya tiene 100 pendientes. Se conserva el borrador." : "The queue already has 100 pending tasks. Your draft is preserved." }
    var queueTextLimit: String { isSpanish ? "Las tareas activas alcanzan el límite de 4 MiB. Se conserva el borrador." : "Active tasks reach the 4 MiB limit. Your draft is preserved." }
    var queueRecovered: String { isSpanish ? "Se aplicaron límites a una cola antigua. Los prompts originales están respaldados en:" : "Limits were applied to an older queue. The original prompts are backed up at:" }

    var queuePersistenceUnavailable: String { isSpanish ? "La cola no está disponible mientras no se pueda cargar o escribir el almacén de sesiones." : "The queue is unavailable until session storage can be loaded and written." }
    var queueUncertain: String { isSpanish ? "Entrega incierta. Revisa el agente antes de reintentar; no se reenviará automáticamente." : "Delivery is uncertain. Check the agent before retrying; this task will not be resent automatically." }
    var queueReviewRetry: String { isSpanish ? "Revisar para reintentar" : "Review before retrying" }
    var queueSaveFailed: String { isSpanish ? "No se pudo guardar la intención de envío. La cola está pausada. Tras resolver el almacenamiento, pulsa Reanudar para continuar las tareas pendientes." : "The delivery intent could not be saved. The queue is paused. After fixing storage, choose Resume to continue pending tasks." }
    var queueResume: String { isSpanish ? "Reanudar" : "Resume" }
    var queuePreparing: String { isSpanish ? "Preparando entrega…" : "Preparing delivery…" }

    var launchAgent: String { isSpanish ? "Iniciar agente" : "Launch agent" }
    var preferredProjectAgent: String { isSpanish ? "Agente de proyecto" : "Project agent" }
    var agentAutomatic: String { isSpanish ? "Automático" : "Automatic" }
    var agentLoadCachedModels: String { isSpanish ? "Leer modelos locales" : "Load local models" }
    var agentCachedModels: String { isSpanish ? "Modelos de la caché local" : "Locally cached models" }
    var agentCachedModelsEmpty: String { isSpanish ? "Sin catálogo local. Introduce un ID o usa el predeterminado." : "No local catalog. Enter a model ID or use the default." }
    var agentModelDefault: String { isSpanish ? "Modelo (vacío = predeterminado)" : "Model (empty = default)" }
    var agentEffort: String { isSpanish ? "Esfuerzo" : "Reasoning effort" }
    var agentDefault: String { isSpanish ? "Predeterminado" : "Provider default" }
    var agentInvalidPreferences: String { isSpanish ? "Modelo o esfuerzo no válido" : "Invalid model or effort" }
    var agentModelNewOnly: String { isSpanish ? "Solo sesiones nuevas. El CLI valida disponibilidad." : "New sessions only. The CLI validates availability." }
    var localUsageTitle: String { isSpanish ? "Historial local" : "Local history" }
    var localUsageConsent: String { isSpanish ? "Permitir lectura local del consumo de los CLI" : "Allow local CLI usage reading" }
    var localUsageHint: String { isSpanish ? "Incluye registros externos a Notchly. Solo se retienen agregados y se borra la caché al cerrar." : "Includes CLI records outside Notchly. Only aggregates are displayed; the cache is cleared on close." }
    var localUsageAnalyze: String { isSpanish ? "Analizar" : "Analyze" }
    var localUsageDays: String { isSpanish ? "días" : "days" }
    var localUsageTokens: String { isSpanish ? "Tokens" : "Tokens" }
    var localUsageReported: String { isSpanish ? "Coste reportado" : "Reported cost" }
    var localUsageEstimated: String { isSpanish ? "Estimación API" : "API estimate" }
    var localUsageUnpriced: String { isSpanish ? "Tokens sin precio conocido" : "Tokens without known price" }
    var localUsageEstimateHint: String { isSpanish ? "La estimación usa tarifas API de referencia; no es una factura del plan." : "Estimates use reference API rates, not a plan invoice." }
    var localUsageNoRecords: String { isSpanish ? "Sin consumo verificable en este período" : "No verified usage in this period" }
    var localUsageClear: String { isSpanish ? "Limpiar agregados" : "Clear aggregates" }
    var quotaCenter: String { isSpanish ? "Cuotas y consumo" : "Quota and usage" }
    var quotaCenterHint: String { isSpanish ? "Lectura por proveedor, sin consultas en segundo plano" : "Per-provider reading, no background requests" }
    var quotaEnable: String { isSpanish ? "Permitir consulta" : "Allow reading" }
    var quotaRead: String { isSpanish ? "Consultar" : "Read" }
    var quotaDisabled: String { isSpanish ? "Desactivado" : "Disabled" }
    var quotaStale: String { isSpanish ? "Dato antiguo" : "Stale reading" }
    var quotaReset: String { isSpanish ? "Reinicio" : "Reset" }
    var quotaResetUnknown: String { isSpanish ? "Reinicio no informado" : "Reset not reported" }
    var quotaRetry: String { isSpanish ? "Disponible para reintentar" : "Retry available" }
    var quotaUnavailable: String { isSpanish ? "No disponible o sin credenciales compatibles" : "Unavailable or no compatible credentials" }
    var quotaAuthentication: String { isSpanish ? "El proveedor rechazó la autenticación" : "Provider rejected authentication" }
    var quotaNetwork: String { isSpanish ? "No se pudo consultar el proveedor" : "Provider request failed" }
    var quotaInvalidResponse: String { isSpanish ? "Respuesta sin cuotas reconocidas" : "No recognized quota in response" }
    var quotaLimited: String { isSpanish ? "Límite de consultas; espera antes de reintentar" : "Request limit; wait before retrying" }
    var quotaClaudeHint: String { isSpanish ? "Claude: abre /usage en su terminal o exporta el statusline oficial. No se accede a tokens." : "Claude: open /usage in its terminal or export the official statusline. No tokens are accessed." }
    var quotaOpenCodeHint: String { isSpanish ? "OpenCode Go: usa la clave local solo para la consulta oficial de Go." : "OpenCode Go: uses the local key only for the official Go usage request." }
    var quotaCodexHint: String { isSpanish ? "Codex: consulta su App Server local sin abrir hilos ni enviar prompts." : "Codex: reads its local App Server without opening threads or sending prompts." }
    var resourceInventory: String { isSpanish ? "Skills y plugins" : "Skills and plugins" }
    var resourceInventoryHint: String { isSpanish ? "Inventario local bajo demanda, sin ejecutar recursos." : "On-demand local inventory, without running resources." }
    var resourceEmpty: String { isSpanish ? "No se encontraron recursos" : "No resources found" }
    var resourceSearch: String { isSpanish ? "Buscar nombre o descripción" : "Search name or description" }
    var resourceAll: String { isSpanish ? "Todos" : "All" }
    var resourceAvailable: String { isSpanish ? "Disponible" : "Available" }
    var resourceShadowed: String { isSpanish ? "Duplicado" : "Duplicate" }
    var resourceEnabled: String { isSpanish ? "Habilitado" : "Enabled" }
    var resourceDisabled: String { isSpanish ? "Deshabilitado" : "Disabled" }
    var resourceConfigured: String { isSpanish ? "Configurado" : "Configured" }
    var resourceUnavailable: String { isSpanish ? "No disponible" : "Unavailable" }
    func resourceScope(_ scope: String) -> String {
        guard isSpanish else { return scope }
        switch scope {
        case "project": return "proyecto"
        case "user": return "usuario"
        case "managed": return "administrado"
        case "custom": return "personalizado"
        case "configured": return "configurado"
        case "system": return "sistema"
        default: return scope
        }
    }
    var gitReview: String { isSpanish ? "Cambios Git" : "Git changes" }
    var gitReviewHint: String { isSpanish ? "Working tree, solo lectura. No se atribuye al agente." : "Read-only working tree, not attributed to an agent." }
    var gitReviewSearch: String { isSpanish ? "Buscar archivo" : "Search file" }
    var gitReviewChoose: String { isSpanish ? "Selecciona un archivo para ver sus cambios." : "Select a file to review its changes." }
    var gitReviewEmpty: String { isSpanish ? "Sin cambios visibles" : "No visible changes" }
    var gitReviewUnavailable: String { isSpanish ? "Repositorio o diff no disponible, limitado o no seguro." : "Repository or diff unavailable, limited, or unsafe." }
    var gitReviewStaged: String { isSpanish ? "Staged" : "Staged" }
    var gitReviewUnstaged: String { isSpanish ? "Working tree" : "Working tree" }
    var gitReviewFiles: String { isSpanish ? "archivos" : "files" }
    var dictation: String { isSpanish ? "Dictado local" : "Local dictation" }
    var dictationHint: String { isSpanish ? "Audio en memoria, reconocimiento en el Mac, inserción sin ejecutar." : "Audio in memory, on-device recognition, insertion without executing." }
    var dictationUnavailable: String { isSpanish ? "El reconocimiento local no está disponible en este dispositivo." : "On-device recognition is unavailable on this device." }
    var dictationDownload: String { isSpanish ? "Descargar idioma" : "Download language" }
    var dictationRelease: String { isSpanish ? "Liberar modelo" : "Release model" }
    var dictationReleaseHint: String { isSpanish ? "macOS gestiona la eliminación física de los modelos compartidos." : "macOS manages physical removal of shared model assets." }
    var dictationInstalled: String { isSpanish ? "Modelo instalado" : "Installed model" }
    var dictationNotInstalled: String { isSpanish ? "Modelo no instalado" : "Model not installed" }
    var dictationRecord: String { isSpanish ? "Grabar" : "Record" }
    var dictationStop: String { isSpanish ? "Detener" : "Stop" }
    var dictationRecording: String { isSpanish ? "Grabando" : "Recording" }
    var dictationInsert: String { isSpanish ? "Insertar texto" : "Insert text" }
    var dictationFailed: String { isSpanish ? "No se pudo completar. Comprueba el modelo, micrófono y estado del terminal." : "Could not complete. Check the model, microphone and terminal state." }
    var dictationStorage: String { isSpanish ? "Cambio de espacio disponible (aprox.)" : "Available space change (approx.)" }
    var imageAttachment: String { isSpanish ? "Última imagen pegada" : "Last pasted image" }
    var imageAttachmentUnconfirmed: String { isSpanish ? "Pegado solicitado; el agente aún no lo ha confirmado." : "Paste requested; agent has not confirmed it." }
    var imageAttachmentClear: String { isSpanish ? "Quitar vista previa" : "Remove preview" }
    var promptNavigation: String { isSpanish ? "Ir a un prompt anterior" : "Go to a previous prompt" }
    var promptNavigationEmpty: String { isSpanish ? "No se identificaron prompts en el scrollback reciente." : "No prompts found in recent scrollback." }
    var promptNavigationStale: String { isSpanish ? "El prompt ya no está disponible o su posición cambió. Actualiza la lista." : "The prompt is no longer available or moved. Refresh the list." }
    var agentTaskProgress: String { isSpanish ? "Tareas internas del agente" : "Agent's internal tasks" }
    var agentTaskProgressHint: String { isSpanish ? "Solo lectura de la conversación exacta; independiente de la cola de prompts." : "Read-only exact conversation; separate from the prompt queue." }
    var agentTaskProgressEmpty: String { isSpanish ? "No hay tareas registradas." : "No recorded tasks." }
    var agentTaskProgressUnavailable: String { isSpanish ? "No se pudo verificar la fuente exacta de tareas." : "The exact task source could not be verified." }
    var attentionCenter: String { isSpanish ? "Centro de atención" : "Agent attention" }
    var attentionCenterHint: String { isSpanish ? "Agentes por prioridad. Selecciona uno para abrir su terminal." : "Agents by priority. Select one to open its terminal." }
    var attentionEmpty: String { isSpanish ? "No hay agentes activos identificados." : "No identified active agents." }
    var attentionWaiting: String { isSpanish ? "Necesita atención" : "Needs attention" }
    var attentionWorking: String { isSpanish ? "Trabajando" : "Working" }
    var attentionDone: String { isSpanish ? "Completado" : "Completed" }
    var attentionIdle: String { isSpanish ? "Inactivo" : "Idle" }
    var attentionUnknown: String { isSpanish ? "Desconocido" : "Unknown" }
    var attentionInterrupted: String { isSpanish ? "Interrumpido" : "Interrupted" }
    var previousOutput: String { isSpanish ? "Salida anterior guardada" : "Previous saved output" }
    var previousOutputHint: String { isSpanish ? "Copia de solo lectura anterior a esta terminal. No forma parte de la salida actual." : "Read-only copy from before this terminal. Not part of the live output." }
    var reopenClosedTab: String { isSpanish ? "Reabrir pestaña cerrada" : "Reopen closed tab" }
    var reopenClosedTabHint: String { isSpanish ? "Restaura el diseño, no los procesos ni la salida" : "Restores layout, not processes or output" }
    var conversations: String { isSpanish ? "Conversaciones locales" : "Local conversations" }
    var conversationPrivacy: String { isSpanish ? "Lectura local de metadatos. La caché se borra al cerrar esta vista." : "Local metadata only. The cache is cleared when this view closes." }
    var conversationSearch: String { isSpanish ? "Buscar título o proyecto" : "Search title or project" }
    var conversationAllProviders: String { isSpanish ? "Todos los agentes" : "All agents" }
    var conversationCurrentProject: String { isSpanish ? "Solo proyecto actual" : "Current project only" }
    var conversationRefresh: String { isSpanish ? "Actualizar" : "Refresh" }
    var conversationClear: String { isSpanish ? "Limpiar caché" : "Clear cache" }
    var conversationUnavailable: String { isSpanish ? "No se pudo verificar la conversación en su fuente original." : "The conversation could not be verified in its original source." }
    var conversationMissingDirectory: String { isSpanish ? "El directorio original ya no está disponible." : "The original directory is no longer available." }
    var conversationResume: String { isSpanish ? "Reanudar conversación" : "Resume conversation" }
    var conversationPending: String { isSpanish ? "La conversación no está ejecutándose. Reanúdala explícitamente." : "The conversation is not running. Resume it explicitly." }
    var conversationLimited: String { isSpanish ? "Lectura limitada o alguna fuente no disponible." : "Scan limited or a source unavailable." }
    var conversationEmpty: String { isSpanish ? "No hay conversaciones en esta búsqueda." : "No conversations match this search." }
    var conversationPrevious: String { isSpanish ? "Anterior" : "Previous" }
    var conversationNext: String { isSpanish ? "Siguiente" : "Next" }
    var agentProvider: String { isSpanish ? "Agente" : "Agent" }
    var agentInstalled: String { isSpanish ? "CLI disponible" : "CLI available" }
    var agentNotInstalled: String { isSpanish ? "CLI no encontrado" : "CLI not found" }
    var agentAvailabilityUnknown: String { isSpanish ? "Disponibilidad sin confirmar" : "Availability unconfirmed" }
    var agentQueueSupported: String { isSpanish ? "Cola de prompts disponible" : "Prompt queue available" }
    var agentQueueUnavailable: String { isSpanish ? "Terminal manual, sin cola automática" : "Manual terminal, no automatic queue" }
    var newAgentTab: String { isSpanish ? "Abrir en una pestaña nueva" : "Open in a new tab" }
    var currentAgentPane: String { isSpanish ? "Iniciar en panel actual" : "Launch in current pane" }
    var newShellDescription: String { isSpanish ? "Shell sin agente" : "Shell without an agent" }
    var continueLastSession: String { isSpanish ? "Continuar última sesión" : "Continue last session" }
    var newTerminal: String { isSpanish ? "Nueva terminal" : "New terminal" }

    var restoreLastCheckpoint: String { isSpanish ? "Restaurar último punto" : "Restore last checkpoint" }
    var checkpointSaved: String { isSpanish ? "Punto guardado" : "Checkpoint Saved" }

    var clickTabToStart: String { isSpanish ? "Haz clic en una pestaña para iniciar" : "Click a project tab to start a terminal session" }
    var noSessions: String { isSpanish ? "Sin sesiones.\nHaz clic en + para crear una." : "No sessions.\nClick + to create a new session." }
    var selectProject: String { isSpanish ? "Selecciona un proyecto" : "Select a project to begin" }

    var restoreCheckpointTitle: String { isSpanish ? "Restaurar último punto" : "Restore last checkpoint" }
    var restoreCheckpointMessage: String { isSpanish ? "Esto sobrescribirá tu directorio actual con el punto de control. ¿Estás seguro?" : "This will overwrite your current working directory with the checkpoint. Are you sure?" }
    var cancel: String { isSpanish ? "Cancelar" : "Cancel" }

    // MARK: - Claude Menu

    var newSessionTitle: String { isSpanish ? "Nueva sesión" : "New Session" }
    var startFresh: String { isSpanish ? "Empezar de cero" : "Start fresh" }
    var continueTitle: String { isSpanish ? "Continuar" : "Continue" }
    var resumeTitle: String { isSpanish ? "Reanudar" : "Resume" }
    var pickConversation: String { isSpanish ? "Elige una conversación" : "Pick a conversation" }
    var useChrome: String { isSpanish ? "Usar Chrome" : "Use Chrome" }
    var skipPermissions: String { isSpanish ? "Saltar permisos" : "Skip Permissions" }

    // MARK: - Settings

    var theme: String { isSpanish ? "Tema" : "Theme" }
    var font: String { isSpanish ? "Fuente" : "Font" }
    var fontAuto: String { isSpanish ? "Automática" : "Auto" }
    var fontSize: String { isSpanish ? "Tamaño de fuente" : "Font Size" }
    var reset: String { isSpanish ? "Restablecer" : "Reset" }
    var decreaseFontSize: String { isSpanish ? "Reducir tamaño de fuente" : "Decrease font size" }
    var increaseFontSize: String { isSpanish ? "Aumentar tamaño de fuente" : "Increase font size" }
    var zoomOutImage: String { isSpanish ? "Alejar imagen" : "Zoom out" }
    var zoomInImage: String { isSpanish ? "Acercar imagen" : "Zoom in" }
    var languageLabel: String { isSpanish ? "Idioma" : "Language" }
    var gpuRenderingLabel: String { isSpanish ? "Renderizado por GPU" : "GPU Rendering" }
    var gpuRenderingHint: String {
        isSpanish
            ? "Texto más nítido y menor uso de CPU. Desactívalo si ves fallos gráficos."
            : "Sharper text and lower CPU usage. Turn off if you see rendering glitches."
    }

    // MARK: - Notifications

    var actionRequired: String { isSpanish ? "Acción requerida" : "Action Required" }
    func needsInput(_ name: String) -> String { isSpanish ? "\(name) necesita tu atención" : "\(name) needs your input" }
    var taskCompleted: String { isSpanish ? "\u{2713} Tarea completada" : "\u{2713} Task Completed" }
    var taskFailed: String { isSpanish ? "\u{2717} Tarea fallida" : "\u{2717} Task Failed" }
    func sessionFinished(_ name: String) -> String { isSpanish ? "\(name) terminó" : "\(name) finished" }

    // MARK: - Tab Context Menu

    var saveCheckpoint: String { isSpanish ? "Guardar punto" : "Save Checkpoint" }
    var restoreLastCheckpointMenu: String { isSpanish ? "Restaurar último punto" : "Restore Last Checkpoint" }
    var moveLeft: String { isSpanish ? "Mover a la izquierda" : "Move Left" }
    var moveRight: String { isSpanish ? "Mover a la derecha" : "Move Right" }
    var sessionHistory: String { isSpanish ? "Historial de sesión" : "Session History" }
    var renameTab: String { isSpanish ? "Renombrar pestaña" : "Rename Tab" }
    var restart: String { isSpanish ? "Reiniciar" : "Restart" }
    var close: String { isSpanish ? "Cerrar" : "Close" }
    var restore: String { isSpanish ? "Restaurar" : "Restore" }
    var duplicateTab: String { isSpanish ? "Duplicar pestaña" : "Duplicate Tab" }
    var openInWorktree: String { isSpanish ? "Abrir en worktree" : "Open in Worktree" }
    var closeWorktreeTitle: String { isSpanish ? "Cerrar worktree" : "Close Worktree" }
    var discardWorktree: String { isSpanish ? "Descartar worktree" : "Discard Worktree" }
    var keepWorktree: String { isSpanish ? "Conservar" : "Keep" }
    func closeWorktreeMessage(_ branch: String) -> String {
        if isSpanish {
            return "Esta pestaña es un worktree (rama \(branch)). Descártalo para borrar el worktree y su rama, o consérvalo para mantener la rama en disco."
        }
        return "This tab is a worktree (branch \(branch)). Discard it to delete the worktree and its branch, or keep it to leave the branch on disk."
    }
    var muteNotifications: String { isSpanish ? "Silenciar notificaciones" : "Mute Notifications" }
    var unmuteNotifications: String { isSpanish ? "Activar notificaciones" : "Unmute Notifications" }
    var dropToOpen: String { isSpanish ? "Suelta para abrir una terminal aquí" : "Drop to open a terminal here" }
    var sleepTab: String { isSpanish ? "Dormir pestaña" : "Sleep Tab" }
    var wakeTab: String { isSpanish ? "Despertar pestaña" : "Wake Tab" }
    var sleepOthers: String { isSpanish ? "Dormir las demás" : "Sleep Other Tabs" }
    var sleepOthersConfirm: String { isSpanish ? "Dormir las demás pestañas" : "Sleep Other Tabs" }
    func sleepOthersConfirmMessage(_ n: Int) -> String {
        if isSpanish {
            return "Se dormirá\(n == 1 ? "" : "n") \(n) pestaña\(n == 1 ? "" : "s") activa\(n == 1 ? "" : "s"). Sus terminales se cierran y se pierde lo que estén ejecutando."
        }
        return "This will sleep \(n) active tab\(n == 1 ? "" : "s"). Their terminals close and any running work is lost."
    }
    var wakeAll: String { isSpanish ? "Despertar todas" : "Wake All Tabs" }
    var hideSleeping: String { isSpanish ? "Ocultar dormidas" : "Hide Sleeping" }
    var showSleeping: String { isSpanish ? "Mostrar dormidas" : "Show Sleeping" }
    func sleepingCount(_ n: Int) -> String {
        isSpanish ? "\(n) dormida\(n == 1 ? "" : "s")" : "\(n) sleeping"
    }

    // MARK: - Split Pane

    var splitRight: String { isSpanish ? "Dividir derecha (⌘D)" : "Split Right (⌘D)" }
    var splitDown: String { isSpanish ? "Dividir abajo (⇧⌘D)" : "Split Down (⇧⌘D)" }
    var splitLeft: String { isSpanish ? "Dividir izquierda" : "Split Left" }
    var splitUp: String { isSpanish ? "Dividir arriba" : "Split Up" }
    var closePane: String { isSpanish ? "Cerrar panel (⇧⌘W)" : "Close Pane (⇧⌘W)" }

    // MARK: - Terminal Context Menu

    var copyOutput: String { isSpanish ? "Copiar salida" : "Copy Output" }
    var copyCommand: String { isSpanish ? "Copiar comando" : "Copy Command" }
    var paste: String { isSpanish ? "Pegar" : "Paste" }
    var revealInFinder: String { isSpanish ? "Mostrar en Finder" : "Reveal in Finder" }
    var openInFinder: String { isSpanish ? "Abrir en Finder" : "Open in Finder" }
    var openInDefaultApp: String { isSpanish ? "Abrir con la app predeterminada" : "Open with Default App" }
    var transparencyLabel: String { isSpanish ? "Transparencia" : "Transparency" }
    var blurLabel: String { isSpanish ? "Desenfoque" : "Blur" }
    var copyPath: String { isSpanish ? "Copiar ruta" : "Copy Path" }

    // MARK: - Search

    var search: String { isSpanish ? "Buscar..." : "Search..." }
    var findPreviousMatch: String { isSpanish ? "Coincidencia anterior" : "Previous match" }
    var findNextMatch: String { isSpanish ? "Coincidencia siguiente" : "Next match" }
    var found: String { isSpanish ? "Encontrado" : "Found" }
    var noResults: String { isSpanish ? "Sin resultados" : "No results" }

    // MARK: - Command Palette

    var runCommand: String { isSpanish ? "Ejecutar comando..." : "Run command..." }
    var deleteCommand: String { isSpanish ? "Eliminar comando" : "Delete Command" }
    var noMatchingCommands: String { isSpanish ? "Sin comandos que coincidan" : "No matching commands" }
    var noSavedCommands: String { isSpanish ? "Aún no hay comandos guardados aquí" : "No saved commands here yet" }

    // MARK: - History

    func historyTitle(_ name: String) -> String { isSpanish ? "Historial: \(name)" : "History: \(name)" }
    var noHistory: String { isSpanish ? "No hay historial disponible para esta sesión." : "No history available for this session." }

    // MARK: - File access

    var fileAccessTitle: String { isSpanish ? "Permisos de archivos" : "File Permissions" }
    var fileAccessFolders: String { isSpanish ? "Archivos y carpetas" : "Files and Folders" }
    var fileAccessFullDiskOptional: String { isSpanish ? "Acceso completo al disco (opcional)" : "Full Disk Access (optional)" }
    var fileAccessHelp: String { isSpanish ? "Revisar permisos…" : "Review permissions…" }
    var fileAccessRetry: String { isSpanish ? "Reintentar lectura" : "Retry reading" }
    var fileAccessPrivacyHint: String { isSpanish ? "macOS bloqueó esta operación. Revisa primero los permisos de la carpeta; este error no demuestra que haga falta acceso completo al disco." : "macOS blocked this operation. Check folder permissions first; this error does not prove Full Disk Access is required." }
    var fileAccessPermissionsHint: String { isSpanish ? "Revisa los permisos y el propietario del archivo o carpeta. El acceso completo al disco no sustituye esos permisos." : "Check the file or folder permissions and owner. Full Disk Access does not replace these permissions." }
    var fileAccessIntroduction: String { isSpanish ? "Notchly no necesita acceso completo al disco para arrancar. Si una operación falla por permisos, su error ofrece ayuda para esa ruta. Puedes revisar aquí Archivos y carpetas. Los cambios de permisos no reinician la app ni repiten comandos." : "Notchly does not need Full Disk Access to launch. If an operation fails because of permissions, its error offers help for that path. You can review Files and Folders here. Permission changes do not restart the app or repeat commands." }
    var fileAccessRetryHint: String { isSpanish ? "Después de ajustar permisos, reintenta la operación manualmente. Si macOS requiere relanzar Notchly, guarda tu trabajo antes de hacerlo." : "After changing permissions, retry the operation manually. If macOS requires relaunching Notchly, save your work before doing so." }

    func fileAccessOperation(_ operation: FileAccessIssue.Operation) -> String {
        switch operation {
        case .preview: return isSpanish ? "Abrir vista previa" : "Open file preview"
        case .history: return isSpanish ? "Leer historial" : "Read history"
        case .zshImport: return isSpanish ? "Importar historial de zsh" : "Import zsh history"
        case .sessionStorage: return isSpanish ? "Guardar o recuperar sesiones" : "Save or restore sessions"
        case .checkpoint: return isSpanish ? "Operación de checkpoint" : "Checkpoint operation"
        case .worktree: return isSpanish ? "Operación de worktree" : "Worktree operation"
        case .dataDeletion: return isSpanish ? "Borrar historial y comandos" : "Erase history and commands"
        case .recoveryBackups: return isSpanish ? "Borrar respaldos de recuperación" : "Erase recovery backups"
        }
    }

    func fileAccessMessage(_ issue: FileAccessIssue) -> String {
        let hint = issue.offersFullDiskAccess ? fileAccessPrivacyHint : fileAccessPermissionsHint
        return fileAccessOperation(issue.operation) + "\n" + issue.path + "\n\n" + hint + "\n\n" + fileAccessRetryHint
    }

    // MARK: - Global hotkey

    var hotkeySettingLabel: String { isSpanish ? "Atajo global (tecla `)" : "Global backtick hotkey" }
    /// Explains what the feature *does*. The permission hint below only shows
    /// when access is missing, so without this the setting names a key without
    /// ever saying what pressing it accomplishes.
    var hotkeySettingDescription: String {
        isSpanish
            ? "Abre y cierra el panel de Notchly con la tecla ` desde cualquier app, sin usar el ratón."
            : "Press ` from any app to show or hide the Notchly panel, without reaching for the mouse."
    }
    /// The monitor intentionally does not consume the keystroke (see
    /// AppDelegate.installHotkeyIfEnabled), so the character still types.
    /// Users who write backticks often need to know that before enabling it.
    var hotkeyTypingCaveat: String {
        isSpanish
            ? "La tecla ` se sigue escribiendo con normalidad, así que al escribirla también se abrirá el panel."
            : "The ` character still types normally, so typing it also opens the panel."
    }
    var hotkeyPermissionHint: String { isSpanish ? "Requiere Monitorización de Entrada para funcionar desde otras apps" : "Needs Input Monitoring to work from other apps" }
    var openInputMonitoringSettings: String { isSpanish ? "Abrir Monitorización de Entrada" : "Open Input Monitoring settings" }

    // MARK: - Notch pill (VoiceOver)

    var statusUnknown: String { isSpanish ? "Estado del proceso desconocido" : "Process state unknown" }
    var statusIdle: String { isSpanish ? "Sin actividad" : "No activity" }
    var statusWorking: String { isSpanish ? "Claude trabajando" : "Claude working" }
    var statusWaitingForInput: String { isSpanish ? "Claude esperando tu entrada" : "Claude waiting for your input" }
    var statusTaskCompleted: String { isSpanish ? "Tarea completada" : "Task completed" }
}
