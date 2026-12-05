# Notchly

A macOS menu bar app that puts Claude Code right in your MacBook's notch. Hover over the notch or click the menu bar icon to open a floating terminal panel with embedded sessions.

Based on [Notchy](https://github.com/adamlyttleapps/notchy) by Adam Lyttle.

[Leer en Español](#notchly-es)

## Features

- **Notch integration** — hover over the MacBook notch to reveal the terminal panel
- **Multi-session tabs** — run multiple Claude Code sessions side by side
- **Split panes** — split any terminal horizontally or vertically for side-by-side workflows
- **Tab reordering** — drag tabs or use Cmd+Shift+Arrow to reorder
- **Live status in the notch** — animated pill shows whether Claude is working, waiting, or done
- **Git checkpoints** — Cmd+S to snapshot your project before Claude makes changes
- **Git worktrees** — open a tab in an isolated worktree to run parallel Claude sessions on the same repo without conflicts
- **Terminal search** — Cmd+F to search through terminal output and scrollback
- **Command palette** — Cmd+P to quickly run saved commands per directory
- **Smart notifications** — macOS alerts with success/error detection when Claude finishes
- **Terminal themes** — 10 built-in themes (Dracula, Nord, Tokyo Night, etc.)
- **Auto-updates** — automatic update checks via Sparkle
- **Bilingual** — English and Spanish UI
- **Working directory persistence** — terminals remember where you were across restarts
- **Centered resize** — panel grows equally from both sides, size persists across sessions
- **Adjustable font size** — Cmd+/Cmd- to resize terminal text

## Installation

### Download

Download the latest `Notchly.dmg` from [Releases](https://github.com/javierpr0/Notchly/releases).

### Distribution signing

New release candidates must be signed with the Ticketero LLC Developer ID Application certificate, use hardened runtime, and be accepted by Apple's notarization service. Older release downloads may predate this signing pipeline.

Verify a downloaded candidate before installing:

```bash
codesign --verify --deep --strict /path/to/Notchly.app
spctl --assess --type execute --verbose=2 /path/to/Notchly.app
```

### Build from source

Requires macOS 26.0+ and Xcode with the macOS 26 SDK.

```bash
xcodebuild -project Notchy.xcodeproj -scheme Notchy -configuration Release build
```

Or open `Notchy.xcodeproj` in Xcode and build (Cmd+B).

### Prepare a local release

Add the version section and comparison link to `CHANGELOG.md`, then run:

```bash
bash scripts/release.sh 1.2.3
```

The scripts require Swift/Python tests, the native terminal and permission-help fixtures and Debug/Release builds before packaging. Distribution additionally requires the Ticketero LLC Developer ID, hardened runtime, secure timestamps and accepted notarization of both the app and DMG. The staged and mounted app, signatures and Gatekeeper acceptance are verified. The result is `build-release/Notchly.dmg`; an optional second argument selects another build directory. The previous DMG is replaced only after all checks pass.

Version control and publication are handled separately. CI uses the same signed packager and provides the generated appcast as an artifact for manual review and commit. The signing configuration and required CI secrets are documented in [Distribution](docs/distribution.md).

## History privacy

Open Settings > History Privacy to control terminal output capture, command recording and zsh import independently. New installations start with all three off. Existing installations keep output and command capture; importing `~/.zsh_history` requires enabling it again.

Disabling capture discards pending writes and keeps existing data. Erase history and commands clears Notchly logs, saved commands and their caches, and disables capture and import. It keeps sessions, queued prompts, recovery backups, visible terminal output and the shell's own history. Recovery backups have a separate delete action with confirmation.

## File permissions

Notchly does not request Full Disk Access at launch or probe other apps' private files. When a file operation fails, its error can offer permission help for that operation and path. Files and Folders is offered first; Full Disk Access is an explicit optional action only after a structured privacy-related denial. Ordinary Unix permission errors do not suggest it.

Preview, history and denied zsh imports can be retried manually after changing permissions. Denied imports are not retried by opening another terminal. Permission help never restarts the app or reruns shell commands, Git operations or queued prompts.

## Keyboard Shortcuts

| Shortcut | Action |
|----------|--------|
| `` ` `` (backtick) | Toggle panel |
| Cmd+D | Split pane right |
| Cmd+Shift+D | Split pane down |
| Cmd+Shift+W | Close focused pane |
| Cmd+] / Cmd+[ | Navigate between panes |
| Cmd+1-9 | Jump to nth tab |
| Cmd+Shift+Left/Right | Move tab left/right |
| Cmd+T | New terminal session |
| Cmd+S | Save checkpoint |
| Cmd+F | Search in terminal |
| Cmd+P | Command palette |
| Cmd+= / Cmd+- | Increase / decrease font |
| Cmd+0 | Reset font size |

## Dependencies

- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) — terminal emulator view (via Swift Package Manager)
- [Sparkle](https://github.com/sparkle-project/Sparkle) — auto-update framework

## License

[MIT](LICENSE)

---

<a id="notchly-es"></a>

# Notchly (Español)

Una app de barra de menu para macOS que pone Claude Code directamente en el notch de tu MacBook. Pasa el cursor sobre el notch o haz clic en el icono de la barra de menu para abrir un panel flotante con sesiones de terminal.

Basado en [Notchy](https://github.com/adamlyttleapps/notchy) por Adam Lyttle.

## Funcionalidades

- **Integracion con el notch** — pasa el cursor sobre el notch del MacBook para revelar el panel
- **Pestanas multi-sesion** — ejecuta multiples sesiones de Claude Code en paralelo
- **Paneles divididos** — divide cualquier terminal horizontal o verticalmente
- **Reordenar pestanas** — arrastra pestanas o usa Cmd+Shift+Flecha
- **Estado en vivo en el notch** — pastilla animada muestra si Claude esta trabajando, esperando o termino
- **Puntos de control Git** — Cmd+S para hacer snapshot de tu proyecto antes de que Claude haga cambios
- **Worktrees de Git** — abre una pestana en un worktree aislado para correr sesiones de Claude en paralelo sobre el mismo repo sin conflictos
- **Busqueda en terminal** — Cmd+F para buscar en el output y scrollback
- **Paleta de comandos** — Cmd+P para ejecutar comandos guardados por directorio
- **Notificaciones inteligentes** — alertas de macOS con deteccion de exito/error
- **Temas de terminal** — 10 temas incluidos (Dracula, Nord, Tokyo Night, etc.)
- **Actualizaciones automaticas** — verificacion automatica via Sparkle
- **Bilingue** — interfaz en ingles y espanol
- **Persistencia de directorio** — las terminales recuerdan donde estabas al reiniciar
- **Redimensionado centrado** — el panel crece equitativamente desde ambos lados
- **Tamano de fuente ajustable** — Cmd+/Cmd- para cambiar el tamano del texto

## Instalacion

### Descarga

Descarga el ultimo `Notchly.dmg` desde [Releases](https://github.com/javierpr0/Notchly/releases).

### Firma de distribución

Los nuevos candidatos de distribución requieren firma Developer ID Application de Ticketero LLC, hardened runtime y notarización aceptada por Apple. Las descargas de versiones antiguas podrían preceder a este flujo de firma.

Verifica el candidato descargado antes de instalarlo:

```bash
codesign --verify --deep --strict /ruta/Notchly.app
spctl --assess --type execute --verbose=2 /ruta/Notchly.app
```

### Compilar desde codigo fuente

Requiere macOS 26.0+ y Xcode con el SDK de macOS 26.

```bash
xcodebuild -project Notchy.xcodeproj -scheme Notchy -configuration Release build
```

O abre `Notchy.xcodeproj` en Xcode y compila (Cmd+B).

### Preparar una release local

Añade la sección de versión y el enlace de comparación a `CHANGELOG.md`, después ejecuta:

```bash
bash scripts/release.sh 1.2.3
```

Los scripts exigen tests Swift/Python, los fixtures nativos de terminal y ayuda de permisos y builds Debug/Release antes de empaquetar. La distribución exige firma Developer ID de Ticketero LLC, hardened runtime, timestamps seguros y notarización aceptada de la app y el DMG. Se comprueban las firmas, la app copiada y montada y la aceptación de Gatekeeper. El resultado queda en `build-release/Notchly.dmg`; el segundo argumento opcional permite otro directorio de build. El DMG anterior se sustituye solo cuando pasan todas las comprobaciones.

El versionado y la publicación se gestionan por separado. CI usa el mismo empaquetador firmado y entrega el appcast para revisión y commit manual. Consulta [Configuración de distribución](docs/distribution.md) para la identidad y los secretos requeridos.

## Privacidad del historial

Abre Ajustes > Privacidad del historial para controlar por separado la captura de salida del terminal, el registro de comandos y la importación de zsh. En instalaciones nuevas los tres controles empiezan desactivados. Al actualizar se conserva la captura de salida y comandos; importar `~/.zsh_history` requiere activarlo otra vez.

Desactivar descarta las escrituras pendientes y conserva los datos anteriores. Borrar historial y comandos elimina logs, comandos y sus cachés de Notchly, y desactiva captura e importación. Conserva sesiones, prompts de la cola, respaldos, salida visible del terminal y el historial propio del shell. Los respaldos de recuperación tienen una acción de borrado separada con confirmación.

## Permisos de archivos

Notchly no solicita acceso completo al disco al arrancar ni sondea archivos privados de otras apps. Si una operación de archivos falla, su error puede ofrecer ayuda para esa operación y ruta. Se ofrece primero Archivos y carpetas; el acceso completo al disco es una acción opcional y explícita tras una denegación estructurada compatible con privacidad. Los errores de permisos Unix no lo sugieren.

Preview, historial e importaciones de zsh denegadas se pueden reintentar manualmente después de ajustar permisos. Abrir otra terminal no reintenta una importación denegada. La ayuda no reinicia la app ni vuelve a ejecutar comandos del shell, operaciones Git o prompts de la cola.

## Atajos de teclado

| Atajo | Accion |
|-------|--------|
| `` ` `` (acento grave) | Abrir/cerrar panel |
| Cmd+D | Dividir panel a la derecha |
| Cmd+Shift+D | Dividir panel hacia abajo |
| Cmd+Shift+W | Cerrar panel enfocado |
| Cmd+] / Cmd+[ | Navegar entre paneles |
| Cmd+1-9 | Saltar a la pestana N |
| Cmd+Shift+Izq/Der | Mover pestana |
| Cmd+T | Nueva sesion de terminal |
| Cmd+S | Guardar punto de control |
| Cmd+F | Buscar en terminal |
| Cmd+P | Paleta de comandos |
| Cmd+= / Cmd+- | Aumentar / disminuir fuente |
| Cmd+0 | Restablecer tamano de fuente |

## Dependencias

- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) — vista de emulador de terminal (via Swift Package Manager)
- [Sparkle](https://github.com/sparkle-project/Sparkle) — framework de actualizaciones automaticas

## Licencia

[MIT](LICENSE)
