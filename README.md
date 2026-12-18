# Notchly

A macOS menu bar app that puts your terminal and coding agents right in your MacBook's notch. Hover over the notch or click the menu bar icon to open a floating terminal panel with embedded sessions.

Based on [Notchy](https://github.com/adamlyttleapps/notchy) by Adam Lyttle, with selected capabilities adapted from Kestro (MIT).

[Leer en Español](#notchly-es)

## Features

- **Notch integration** — hover over the MacBook notch to reveal the terminal panel
- **Multi-session tabs**: run terminal and coding agent sessions side by side
- **Split panes** — split any terminal horizontally or vertically for side-by-side workflows
- **Tab reordering** — drag tabs or use Cmd+Shift+Arrow to reorder
- **Live status in the notch**: animated pill shows agents working, waiting, or done
- **Git checkpoints**: Cmd+S to snapshot your project before an agent makes changes
- **Git worktrees**: open a tab in an isolated worktree to run parallel sessions on the same repo without conflicts
- **Terminal search** — Cmd+F to search through terminal output and scrollback
- **Command palette** — Cmd+P to quickly run saved commands per directory
- **Smart notifications**: macOS alerts with supported agent completion and attention detection
- **Terminal themes** — 10 built-in themes (Dracula, Nord, Tokyo Night, etc.)
- **Auto-updates** — automatic update checks via Sparkle
- **Bilingual** — English and Spanish UI
- **Working directory persistence** — terminals remember where you were across restarts
- **Centered resize** — panel grows equally from both sides, size persists across sessions
- **Adjustable font size** — Cmd+/Cmd- to resize terminal text

### What's new in v0.36.0

- Menus and lists respond to the pointer with hover and press feedback; settings use one toggle style and scroll to fit the screen.
- Git review colors changes by status and quota bars warn at 70 and 90 percent.
- Better accessibility: named icon buttons, tabs and palette rows as buttons, and Reduce Motion support.
- Includes the 0.35.1 changes: simpler notch quick actions and a context-aware task queue.
- [Full changelog](CHANGELOG.md#0360---2026-12-18). The multi-agent integrations introduced in v0.35.0 remain available below.

### Coding agent integrations

- Launch Claude Code, Codex, OpenCode, Hermes, Gemini CLI, Kiro or Grok Build from the agent menu when installed. Choose the default project agent, model and effort where supported. Agent identity is tied to the actual foreground process.
- Review waiting agents from the notch, attention center or macOS notification. Review opens the correct pane without sending input. Closing, sleeping or replacing a running process requires confirmation.
- Open local conversations explicitly from Claude, Codex, OpenCode and Hermes; resume the exact conversation when its source and directory are available. Reopen closed tab layouts with Cmd+Shift+T. Previous captured output is displayed separately from the live shell.
- Inspect internal task progress for identified Claude, Codex and OpenCode conversations, and navigate previous prompts without submitting new input. Persistent prompt queues remain limited to supported Claude and OpenCode sessions.
- View opt-in provider quotas and local usage. [Quota sources and limitations](docs/quotas.md).
- Use shell suggestion navigation, terminal links, image and text previews, and native clipboard image paste in compatible Claude/Codex sessions. [On-device dictation](docs/dictation-local.md) uses Apple speech assets, with explicit download and microphone controls.
- Open read-only Git changes and the local skill/plugin inventory on demand. Inventory shows recognized metadata/configuration, not proof the CLI loaded a resource; it never installs or executes one.

Agent availability, commands, models, quota sources and history formats depend on each provider's installed version and configuration. The automated verification uses synthetic local fixtures, not authenticated personal sessions.

## Installation

### Download

Download [Notchly v0.36.0 (DMG)](https://github.com/javierpr0/Notchly/releases/download/v0.36.0/Notchly.dmg) for Apple Silicon and Intel, or browse [Releases](https://github.com/javierpr0/Notchly/releases). Requires macOS 26.0 or later.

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

Version control and publication are handled separately. CI uses the same signed packager and provides the generated appcast as an artifact for manual review and commit. The Sign Published Update workflow also signs an already notarized published DMG with the existing Sparkle key, without requiring Apple distribution credentials. The signing configuration and required CI secrets are documented in [Distribution](docs/distribution.md).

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
| Cmd+Shift+T | Reopen closed tab layout |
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

Una app de barra de menu para macOS que pone tu terminal y tus agentes de código directamente en el notch de tu MacBook. Pasa el cursor sobre el notch o haz clic en el icono de la barra de menu para abrir un panel flotante con sesiones de terminal.

Basado en [Notchy](https://github.com/adamlyttleapps/notchy) por Adam Lyttle, con capacidades seleccionadas de Kestro (MIT).

## Funcionalidades

- **Integracion con el notch** — pasa el cursor sobre el notch del MacBook para revelar el panel
- **Pestañas multisesión**: ejecuta terminales y agentes de código en paralelo
- **Paneles divididos** — divide cualquier terminal horizontal o verticalmente
- **Reordenar pestanas** — arrastra pestanas o usa Cmd+Shift+Flecha
- **Estado en vivo en el notch**: pastilla animada muestra agentes trabajando, esperando o finalizados
- **Puntos de control Git**: Cmd+S para guardar un snapshot antes de que un agente haga cambios
- **Worktrees de Git**: abre una pestaña en un worktree aislado para ejecutar sesiones en paralelo sobre el mismo repo sin conflictos
- **Busqueda en terminal** — Cmd+F para buscar en el output y scrollback
- **Paleta de comandos** — Cmd+P para ejecutar comandos guardados por directorio
- **Notificaciones inteligentes** — alertas de macOS con deteccion de exito/error
- **Temas de terminal** — 10 temas incluidos (Dracula, Nord, Tokyo Night, etc.)
- **Actualizaciones automaticas** — verificacion automatica via Sparkle
- **Bilingue** — interfaz en ingles y espanol
- **Persistencia de directorio** — las terminales recuerdan donde estabas al reiniciar
- **Redimensionado centrado** — el panel crece equitativamente desde ambos lados
- **Tamano de fuente ajustable** — Cmd+/Cmd- para cambiar el tamano del texto

### Novedades de v0.36.0

- Menús y listas responden al puntero con hover y pulsación; los ajustes usan un solo estilo de interruptor y hacen scroll según la pantalla.
- Cambios Git coloreados por estado y barras de cuota que avisan al 70 y al 90 por ciento.
- Mejor accesibilidad: botones de icono con nombre, pestañas y filas de la paleta como botones, y soporte de Reducir movimiento.
- Incluye lo de 0.35.1: acciones rápidas del notch más simples y cola de tareas contextual.
- [Cambios completos](CHANGELOG.md#0360---2026-12-18). Las integraciones multiagente de v0.35.0 se mantienen.

### Integraciones de agentes de código

- Inicia Claude Code, Codex, OpenCode, Hermes, Gemini CLI, Kiro o Grok Build desde el menú si están instalados. Elige agente predeterminado del proyecto, modelo y esfuerzo cuando sean compatibles. Se identifica el proceso real en primer plano.
- Revisa agentes que requieren atención desde el notch, el centro de atención o una notificación de macOS. Se abre el pane correcto sin enviar input. Cerrar, dormir o reemplazar un proceso activo requiere confirmación.
- Abre explícitamente conversaciones locales de Claude, Codex, OpenCode y Hermes y reanuda la conversación exacta cuando su fuente y directorio estén disponibles. Recupera layouts cerrados con Cmd+Shift+T. La salida anterior capturada permanece separada del shell activo.
- Consulta progreso interno de conversaciones identificadas de Claude, Codex y OpenCode, y navega prompts previos sin enviar input. La cola persistente se mantiene limitada a sesiones compatibles de Claude y OpenCode.
- Consulta cuotas por proveedor y consumo local de forma voluntaria. [Fuentes y límites de cuotas](docs/quotas.md).
- Usa navegación de sugerencias del shell, enlaces, vistas previas de imágenes y texto, y pegado nativo de imágenes en sesiones compatibles de Claude/Codex. El [dictado local](docs/dictation-local.md) utiliza recursos de voz de Apple con controles explícitos de descarga y micrófono.
- Abre cambios Git de solo lectura y un inventario local de skills y plugins bajo demanda. El inventario muestra metadata y configuración reconocidas, no certifica su carga por el CLI, y nunca instala ni ejecuta recursos.

La disponibilidad de agentes, comandos, modelos, cuotas e historiales depende de la versión y configuración del proveedor. Las pruebas automatizadas utilizan fixtures locales sintéticos, no sesiones personales autenticadas.

## Instalacion

### Descarga

Descarga [Notchly v0.36.0 (DMG)](https://github.com/javierpr0/Notchly/releases/download/v0.36.0/Notchly.dmg) para Apple Silicon e Intel, o consulta [Releases](https://github.com/javierpr0/Notchly/releases). Requiere macOS 26.0 o posterior.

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

El versionado y la publicación se gestionan por separado. CI usa el mismo empaquetador firmado y entrega el appcast para revisión y commit manual. El workflow Sign Published Update permite firmar un DMG publicado y notarizado con la clave Sparkle existente, sin necesitar credenciales de distribución de Apple. Consulta [Configuración de distribución](docs/distribution.md) para la identidad y los secretos requeridos.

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
| Cmd+Shift+T | Recuperar layout de pestaña cerrada |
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
