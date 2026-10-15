# Plan: Auditoría Notchly — Mejoras y Correcciones

## Complejidad: Complejo

Plan de mejora basado en auditoría exhaustiva del codebase (correctness, performance, seguridad, arquitectura). Se ejecuta top-down, de crítico a bajo.

---

## Fase 1 — CRÍTICO (crash + RCE)

- [x] ~~**1.1** Fix force-unwrap `NSScreen.builtIn` en `AppDelegate.swift:143`~~ — falso positivo, `NSScreen.builtIn` ya tiene `?? main` fallback en `NotchWindow.swift:424`
- [x] ~~**1.2** Fix force-unwrap `NSScreen.builtIn` en `NotchWindow.swift`~~ — mismo caso, ya guardado
- [x] **1.3** Shell whitelist — `TerminalManager.isAllowedShell` valida shell sólo en `/bin/`, `/usr/bin/`, `/usr/local/bin/`, `/opt/homebrew/bin/`
- [x] **1.4** Trust prompt para `.notchy.json` command/shell — nuevo `ProjectTrustStore` con prompt único por directorio
- [x] **1.5** Env vars blacklist — `TerminalManager.isSafeEnvKey` bloquea `DYLD_*`, `LD_*`, `PATH`, `SHELL`, `HOME`, `USER`, `LOGNAME`, `TMPDIR`, `IFS`
- [x] **1.6** CVDisplayLink leak — `stop()` ahora libera referencia retenida, no fuga si callback nunca dispara

## Fase 2 — ALTO (races + injection paths)

- [x] ~~**2.1** Race `Task.sleep` en `SessionStore.swift:276`~~ — falso positivo, el guard en `firstIndex(where:)` + check de `paneStatuses[paneId] == .idle` ya cubre cierre de sesión
- [x] **2.2** Invalidar `statusDebounceTimer` y `autocompleteDebounceTimer` en deinit de `ClickThroughTerminalView`
- [x] **2.3** OSC 7 — canonicaliza con `standardizedFileURL`, rechaza NUL/CR/LF, valida que es directorio existente
- [x] **2.4** Git ref injection — `CheckpointManager.sanitizeRefComponent` aplica a `createCheckpoint` y `checkpoints(for:)`
- [x] **2.5** Temp index — directorio padre único con permisos `0o700` evita TOCTOU symlink
- [x] ~~**2.6** `TerminalPanel.swift:100` race~~ — falso positivo, `handleDidResize` corre en main thread; `isAdjustingFrame` es guard de re-entrada de `super.setFrameOrigin`, no race entre hilos

## Fase 3 — PERFORMANCE (HIGH impact)

- [x] ~~**3.1** Status classification — limitar `extractAllLines()`~~ — falso positivo, `hasWorkingIndicator()` ya itera solo últimas 5 filas; `extractAllLines` solo se llama desde context menu, no del status check
- [x] **3.2** Autocomplete — `AutocompleteEngine.lowercasedCache` evita re-lowercase por keystroke
- [x] ~~**3.3** CommandStore — debounce `saveCommands()`~~ — descartado, `recordCommand` solo dispara en Enter (no por keystroke)
- [x] **3.4** SessionStore — `persistSessions()` ahora con `persistDebounceTask` 1.5s, `saveSessions()` mantiene flush inmediato para `applicationWillTerminate`
- [x] ~~**3.5** `terminalStatus` cache~~ — descartado, O(panes) ≤ 4, trivial

## Fase 4 — MEDIO

- [x] **4.1** Errores silenciosos — `do/catch` en `restoreSessions` (preserva blob corrupto en `.corrupt` key) y `persistNow` con `logger.error`
- [x] ~~**4.2** Status state de-duplication~~ — falso positivo, `TerminalSession.paneStatuses` ya es single source; `SessionStore` solo accede via session
- [x] **4.3** Path canonicalización CommandStore — `URL(fileURLWithPath:).standardizedFileURL.path` antes de SHA256
- [ ] **4.4** Context menu symlinks — pendiente, requiere lógica de resolución cuidadosa
- [x] ~~**4.5** Notification `NotchyNotchStatusChanged` coalescing~~ — ya existe (`if newAggregate != previousAggregate` en `updateTerminalStatus`)

## Fase 5 — ARQUITECTURA / BAJO

- [x] **5.1** Renombrar `BotdockApp.swift` → `NotchyApp.swift` (vía `git mv`)
- [ ] **5.2** Extraer magic numbers a `Constants.swift` — pendiente, refactor cosmético
- [x] **5.3** Validar formato hash git — `CheckpointManager.isValidGitObjectHash` (SHA-1/SHA-256, hex)
- [ ] **5.4** Fuzzy match `[Character]` — pendiente, micro-opt
- [ ] **5.5** Diferir setup de `NotchWindow` — pendiente, requiere medir startup primero
- [x] **5.6** Git via `PATH` env — `CheckpointManager.gitPath` ahora recorre `$PATH` primero, fallbacks después

## Fase 6 — Feature: Sleep Tabs + Perf adicional

- [x] **6.1** `TerminalStatus.sleeping` + `TerminalSession.isSleeping` + `PersistedSession.isSleeping?` (back-compat)
- [x] **6.2** `SessionStore.sleepSession`/`wakeSession`/`toggleSleep` — mata procesos por pane, conserva splitRoot/workingDirectory, fuerza hasStarted=false para re-spawn limpio
- [x] **6.3** `selectSession` auto-wake si tab está dormida
- [x] **6.4** `updateTerminalStatus` ignora updates de panes huérfanos en sesión durmiendo (race con teardown)
- [x] **6.5** `TerminalManager.destroyTerminal` ahora hace `removeFromSuperview` → cierra PTY inmediato
- [x] **6.6** Context menu entry "Dormir/Despertar pestaña" en `SessionTabBar`
- [x] **6.7** Status indicator: ícono `moon.fill` para sleeping
- [x] **6.8** `notchStatusColor` retorna `.systemGray` para sleeping
- [x] **6.9** Localización ES/EN (`sleepTab`, `wakeTab`)
- [x] **6.10** SessionHistoryManager batching — buffer en memoria por sesión, flush en debounce 250ms o backpressure 32KB; drain en quit/readHistory/deleteHistory
- [x] **6.11** `extractStatusSnapshot` tail-only — solo últimas 40 filas en lugar de full buffer (~60% menos lecturas por tick de status durante output pesado)

## Resumen ejecución

**Build verificado**: `xcodebuild ... BUILD SUCCEEDED` tras todos los cambios.

**Items completados**: 25
**Items descartados (falsos positivos / ya hechos)**: 8
**Items pendientes (refactor mayor o cosmético)**: 4

### Archivos modificados
- `Notchy/TerminalManager.swift` — shell whitelist, env blacklist, trust gate, OSC 7 canonical, deinit cleanup
- `Notchy/NotchWindow.swift` — `CVDisplayLinkWrapper.stop()` libera retain pendiente
- `Notchy/CheckpointManager.swift` — `sanitizeRefComponent`, hash validation, temp dir 0o700, `$PATH` resolución
- `Notchy/SessionStore.swift` — persist debounce, error logging
- `Notchy/CommandStore.swift` — canonicalize antes de hash
- `Notchy/AutocompleteEngine.swift` — lowercased cache
- `Notchy/ProjectTrustStore.swift` — **nuevo**, gate de trust por directorio
- `Notchy/NotchyApp.swift` — renombrado desde `BotdockApp.swift`

## Fuera de scope (separar)

- Split SessionStore (god object) — refactor mayor, requiere planning aparte
- Dependency injection / tests target — requiere planning aparte
- Accesibilidad VoiceOver completa — requiere planning aparte
- Migración NotificationCenter → @Observable — requiere planning aparte

---

## Tareas

(ver checklist arriba)

## Revisión global del 14 de octubre de 2026

Complejidad: Complejo. Se reutiliza este plan para evitar duplicar la auditoría.

Alcance: árbol de trabajo actual, incluidos los cambios previos sin commit. La primera fase es de diagnóstico y pruebas aisladas. Las correcciones se concretarán con evidencia, criterios de aceptación y confirmación del plan antes de modificar comportamiento.

### Tareas verificables

- [x] Ejecutar la suite existente para establecer la línea base: 131 tests, 0 fallos.
- [x] Compilar la aplicación: se instaló Metal Toolchain 27A266a y los builds Debug y Release pasan.
- [x] Revisar terminal, configuración de confianza, entrada de texto, enlaces y acceso a archivos.
- [x] Revisar persistencia, privacidad, Git, actualizaciones, dependencias y CI.
- [x] Revisar colas, timers, renderizado, cachés y crecimiento de memoria/disco.
- [x] Reproducir los hallazgos principales en entornos temporales sin ejecutar operaciones Git de escritura ni tocar datos personales.
- [x] Registrar prioridades, evidencia, limitaciones y propuesta de corrección con verificación.

Criterios: cada hallazgo debe incluir un flujo alcanzable, ubicación concreta y una prueba o razonamiento verificable. Separar riesgos demostrados de hipótesis y mediciones pendientes. No atribuir mejoras de rendimiento sin medición. No alterar los cambios anteriores del usuario.

### Revisión y correcciones propuestas

Informe: `docs/auditoria_seguridad_rendimiento_2026_10_14.md`.
Reproducciones: `docs/audit_checks_2026_10_14.py`.

La auditoría inicial registró seis hallazgos de prioridad alta y siete de fiabilidad/rendimiento, más decisiones explícitas de seguridad. La primera tanda posterior corrigió siete hallazgos; las tareas restantes se conservan abiertas a continuación.

- [x] Confirmar el plan de la primera tanda: autorizado por el usuario el 14 de octubre de 2026. Sin commits.
- [x] Corregir Sparkle, permisos de sesiones, directorios de checkpoints, identidad de worktrees, runner de procesos, versiones futuras y appcast con tests.
- [x] Confirmar y corregir destinatario, entrega, recuperación y retención de tareas de la cola.
- [x] Corregir límites de almacenamiento, cachés y operaciones bloqueantes de UI; comparar mediciones antes y después.
- [x] Resolver rutas de pegado y previews, acordar políticas de OSC 52, URL y confianza; mejorar CI y distribución.
- [ ] Verificar CI hospedado y protección de ramas tras subir los cambios; Developer ID/notarización y mediciones gráficas quedan fuera de estas tandas.

### Primera tanda autorizada

- [x] Instalar Metal Toolchain y verificar un build completo.
- [x] Añadir regresiones de permisos `0700`/`0600`, backups privados y archivo incompatible que no se sobrescribe.
- [x] Mantener alcance de checkpoints en el directorio del proyecto, con regresiones para directorios anidados.
- [x] Usar ruta estable de worktree, validar ruta/repo/rama y abortar descarte y cierre ante fallos; verificar con ejecutor simulado, sin Git de escritura real.
- [x] Compartir runner que drene ambas salidas y limite memoria, tiempo y cancelación; probar stdout/stderr simultáneos, overflow y timeout.
- [x] Reparar sustitución de items XML del appcast con tests de versiones intermedias, idempotencia, atributos escapados y rechazo de DTD y entidades.
- [x] Exigir Sparkle corregido y resolver lockfile sin actualizar SwiftTerm deliberadamente.
- [x] Ejecutar suite Swift, tests Python, builds Debug y Release y revisión automática de seguridad; documentar resultados y límites de la tanda.

### Revisión de la primera tanda

152 tests Swift y cinco tests Python pasan. Builds Debug y Release correctos. Siete hallazgos corregidos: A01, A03, A04, A05, A06, A11 y A13. No se introdujeron nuevos mensajes de warning frente a la línea base. Se verificó número constante de ejecuciones Git en la validación de listas de worktrees. Bandit mantiene alertas de ElementTree, con el riesgo de DTD y entidades mitigado explícitamente y cubierto por tests. No se probaron borrados reales de Git ni actualizaciones de la app en vivo. Sin commits.

### Segunda tanda autorizada

El usuario autorizó corregir la cola con tests y build, sin commits. Solo son elegibles los agentes administrados por Notchly. Los agentes escritos manualmente en un shell quedan excluidos. Los lanzamientos administrados ejecutan directamente el binario del agente en su PTY y no vuelven a un shell interactivo al salir. El entorno de login se resuelve con un comando fijo en un proceso separado y acotado, que nunca recibe prompts. Se conservará el panel destinatario de cada tarea; las tareas interrumpidas no se reenviarán automáticamente.

- [x] Reproducir el envío de un prompt al shell con un fixture aislado y cubrir las puertas de entrega antes de cambiar el comportamiento.
- [x] Identificar lanzamientos administrados y ejecutar directamente el agente, sin fallback a shell.
- [x] Verificar proceso y grupo de foreground, prompt vacío, estado de actividad y bracketed paste en cada entrega; fallar cerrado ante datos desconocidos.
- [x] Vincular tareas al panel, consumir el estado listo al enviar y confirmar actividad o una respuesta nueva y disponibilidad estable antes de avanzar FIFO; separar la cola del umbral de notificación de siete segundos.
- [x] Invalidar callbacks de terminales reemplazados y recuperar cancelación, cierre, sleep y reinicio sin replay de tareas en curso.
- [x] Deshabilitar la cola para terminales comunes y mostrar el motivo al usuario.
- [x] Ejecutar pruebas de regresión, fixtures de proceso/PTY, suite completa, build y análisis automático de seguridad. Documentar límites sin afirmar que el texto de un TUI es un protocolo de confirmación.

Resultado de la segunda tanda: 163 tests Swift y nueve tests Python pasan. Builds Debug y Release correctos, sin nuevos mensajes de warning. Fixtures de PTY y resolución de ambos agentes locales verificados. Informe actualizado con la dependencia del TUI, ausencia de ACK, límite del debounce de persistencia y confianza en los ejecutables locales. No se hicieron commits.

### Tercera tanda autorizada

El usuario autorizó los límites de historial y comandos, cachés acotadas y extracción de accesos bloqueantes de UI, con tests y build, sin commits. Eligió omitir comandos mayores de 16 KiB del autocompletado sin truncarlos ni modificar su ejecución. Se mantiene la importación de zsh y la retención visible de tareas de la cola. Se conservan frecuencia y recencia para elegir los 500 comandos retenidos.

- [x] Historial con límite efectivo de 5 MiB tras cada flush, rotación a una cola de hasta 3 MiB incluso sin newline, lectura acotada y permisos privados.
- [x] Límite de 500 comandos tras carga, importación, registro y guardado; lectura de zsh acotada; rechazo de comandos mayores de 16 KiB, sin truncarlos.
- [x] Cachés, snapshots pendientes y metadatos de seeding acotados; comprobar evicción, reapertura, borrados y cambios pendientes sin pérdida.
- [x] Paleta y autocomplete con entrega asíncrona y protección de resultados obsoletos, sin queue.sync en UI.
- [x] Snapshots de checkpoints por repositorio fuera de main; contar llamadas con 1, 10 y 50 sesiones compartidas.
- [x] Arranque/configuración, validación OSC 7 y operaciones de worktree fuera de main, manteniendo confianza, identidad y sesión objetivo.
- [x] Lectura y guardado de sesiones fuera de main, con un snapshot pendiente, flush final y protección de versiones incompatibles.
- [x] Regresiones y cargas de 1.000/10.000 operaciones con fixtures; demostrar el hilo de I/O, ejecutar suite, tests Python, builds y revisión automática de seguridad.

La sincronización final al terminar la aplicación se conserva para no perder escrituras pendientes. El análisis de previews y la política de privacidad del historial siguen en la siguiente tanda.

Resultado: 187 tests Swift y nueve tests Python pasan. Builds Debug y Release sin nuevos warnings. Historial sin newline a 3 MiB, comandos a 500 y cachés verificadas por entradas y bytes. Dos consultas Git con 1, 10 y 50 sesiones y con 50 worktrees comunes. Pruebas de carga de 1.000/10.000 operaciones y coalescing de snapshots/OSC 7. Revisión automática de seguridad y diff correctos. Permanecen la retención de tareas y los previews de la siguiente tanda. No se hicieron commits.


### Cuarta tanda autorizada

El usuario autorizó unificar el pegado, proteger previews y verificar tests/build, además de un commit de los cambios sólidos. Se conserva el límite de 5 MiB del preview. Los enlaces simbólicos finales y archivos especiales se rechazan; las imágenes se decodifican desde los bytes ya validados, solo el primer frame y con un máximo de 16 millones de píxeles. El fallback externo se mantiene para archivos regulares grandes o formatos no soportados, únicamente si la solicitud sigue vigente. Un fallo de acceso no provoca apertura externa.

- [x] Unificar Cmd+V y menú contextual con saneamiento y bracketed paste según el modo del terminal, sin añadir Enter; compartir framing con la cola.
- [x] Leer previews mediante descriptor regular, sin seguimiento de symlinks finales, con límite de tamaño y cancelación durante la lectura.
- [x] Acotar decodificación de imágenes y distinguir rechazo de fallback válido.
- [x] Propagar cancelación al worker e invalidar resultados al reemplazar o cerrar el preview antes de cualquier efecto.
- [x] Probar archivos especiales, límites, controles, cancelación y resultados obsoletos; ejecutar suite, Python, Debug/Release y revisión automática de seguridad.
- [x] Revisar cambios acumulados e identidad Git para un commit coherente con el alcance verificado, sin push.

Ajuste de verificación: el fixture BMP incompleto no publica dimensiones en ImageIO. Se reemplaza por un PNG válido de 4001 x 4000 píxeles comprimido por ImageIO. La prueba debe demostrar que pesa menos de 5 MiB, que sus dimensiones se leen y que el loader rechaza la decodificación por el límite de píxeles.

Resultado de la cuarta tanda: 207 tests Swift y nueve tests Python pasan. Builds Debug y Release sin nuevos warnings. Pegado unificado, tipos no regulares rechazados, lectura y píxeles acotados y cargas canceladas/obsoletas descartadas. Revisión automática, reproducción y diff completados. El commit autorizado agrupa el alcance acumulado revisado; no incluye push. OSC 52, URLs, renovación de confianza, distribución y retención de tareas permanecen pendientes.

Revisión de identidad: cada apertura del mismo archivo recibe un UUID diferente y el contenido visible queda asociado a esa apertura. Una tarea cancelada se rechaza antes de modificar el token vigente. La regresión de reapertura está en la suite.

Ajuste de ejecución final: un lanzamiento de tests coincidió con el final del build Release y falló por `build.db` bloqueado. Release terminó correctamente. Se verifica su salida antes de relanzar la suite secuencialmente; no se cambia código ni se omite la suite.


### Quinta tanda autorizada

El usuario autorizó proteger OSC 52, restringir esquemas URL y renovar confianza, con tests/build y commit de cambios sólidos. Confirmó bloquear OSC 52 y admitir solo http, https y mailto. Se mantiene copia manual y navegación explícita de archivos locales. No se añade permiso por terminal ni nuevos esquemas.

La configuración se aprueba por ruta canónica y SHA-256 de los bytes exactos leídos (máximo 64 KiB). Cambios de command, shell, env, campos desconocidos o formato vuelven a requerir aprobación. Las decisiones antiguas sin huella no se convierten en aprobación automática. Rechazar una versión no silencia una versión diferente. Se aplicará siempre el snapshot inspeccionado, nunca datos releídos sin aprobación. La comprobación ocurre al crear/reiniciar terminales; no reinicia procesos ya ejecutándose.

- [x] Inspeccionar el callback real de SwiftTerm y verificar OSC 52 y el delegado de enlaces con un fixture aislado.
- [x] Bloquear OSC 52 antes del decoder, conservar copia manual y reenviar intactos teclado, resize, CWD y demás callbacks nativos.
- [x] Compartir allowlist y validación de URL entre links OSC 8, detección implícita y rutas sin esquema; exigir clic explícito en el terminal vivo.
- [x] Persistir confianza y rechazo por ruta+huella, renovar decisiones legacy, revalidar tras el diálogo y descartar solicitudes canceladas/obsoletas.
- [x] Regresiones negativas y de concurrencia con datos temporales, fixture del delegado real sin tocar portapapeles ni abrir apps, suite Swift/Python, builds Debug/Release secuenciales y análisis de seguridad.
- [x] Revisar diff e identidad Git para el commit autorizado, sin push.

Resultado de la quinta tanda: 228 tests Swift y nueve Python pasan. Debug/Release secuenciales, sin nuevos warnings. Fixture con SwiftTerm real, ocho callbacks y PTY de envío/resize correctos. OSC 52 bloqueado explícitamente, allowlist aplicada al delegado real y confianza por huella con revalidación. Se corrigió en el informe la interpretación inicial del puente OSC 52 en macOS 1.12.0. Diff y seguridad revisados para el commit autorizado; sin push.

Revisión final de contexto: el caller comprueba también presencia del panel, estado despierto y generación del modelo antes de pedir/aplicar configuración, con regresión de cierre, reinicio y sleep durante aprobación.


### Sexta tanda autorizada

El usuario confirmó 100 pendientes, una tarea en curso, 100 finalizadas, 64 KiB por prompt y 4 MiB de texto total por cola. Se rechaza el exceso sin truncar ni borrar el borrador; se retira primero el historial finalizado antiguo. Las colas anteriores se respaldan con permisos privados antes de aplicar los límites, priorizando la tarea en curso y las primeras pendientes válidas. La restauración conserva la cancelación sin replay. El appcast se entregará como artefacto, sin commit/push automático del workflow. Commit local de esta tanda autorizado.

- [x] Cubrir límites UTF-8, FIFO, presupuesto compartido, transiciones y carga/restauración con regresiones y carga de 10.000 tareas.
- [x] Acotar la cola y comunicar rechazo conservando el borrador. Respaldar originales antes de normalizar disco/UserDefaults, mostrar ubicación y fallar sin sobrescribir ante errores.
- [x] Compartir verificación secuencial de Swift, Python, Debug/Release y fixture nativo entre PR/main y tags, con dependencias bloqueadas y permisos mínimos.
- [x] Condicionar releases al éxito de verificación; entregar appcast como artefacto y eliminar Git de escritura automatizado.
- [x] Ejecutar verificaciones completas, revisar seguridad/diff, documentar límites y verificar identidad antes del commit autorizado.

Resultado de la sexta tanda: 241 tests Swift y 14 Python, fixture nativo y builds Debug/Release correctos también desde DerivedData limpio. Retención y rechazo atómico, respaldo privado y recuperación sin replay cubiertos; 10.000 finalizaciones mantienen 100 registros. Actionlint 1.7.12, sintaxis shell y firma estricta pasan. Avisos de recursos SwiftTerm con Xcode 27 documentados y sin supresión. Seguridad/diff revisados, sin nuevas consultas de datos. Identidad global, local y efectiva comprobada para el commit autorizado; sin push. CI hospedado y reglas de rama pendientes de comprobar tras subir los cambios.


### Revisión de pendientes después de la sexta tanda

Revisión previa a la séptima tanda, posteriormente autorizada por el usuario. Se revisaron el informe, los workflows, los scripts locales y los flujos de cola/persistencia/privacidad. Las correcciones originales A01-A13 están implementadas; permanecen límites de recuperación, distribución y verificación en vivo. No se ejecutaron scripts de release ni operaciones Git de escritura en esta revisión.

Prioridad alta: evitar reenvíos automáticos tras una caída. `SessionStore.startNextQueuedTaskIfPossible` envía antes del guardado diferido. Un fixture con el modelo y persistencia reales conserva `queued` en disco, envía a un transporte simulado, omite el guardado posterior y restaura: memoria `running`, disco restaurado `queued`, dos entregas simuladas. Evidencia temporal: `/tmp/notchly-audit-pending-review.log`. Es una reproducción de la ventana de persistencia ya documentada en la segunda tanda, sin agentes reales.

Prioridad alta antes de distribuir: `scripts/release.sh` conserva commit automático, push, pull con rebase y borrado/recreación de tags/releases bajo `--force`. `scripts/build-dmg.sh` no exige la verificación común, no fija versiones desde el lockfile e ignora fallos de firma de componentes. La sexta tanda endureció los workflows, no estas vías locales. La recomendación es convertir release.sh en preparación/validación sin mutaciones Git ni publicación y alinear build-dmg.sh con los requisitos de CI. Este cambio de flujo debe confirmarse antes de implementarlo.

#### Séptima tanda autorizada: recuperación conservadora de la cola

- [x] Confirmar la política: autorizado por el usuario. Ante entrega incierta, cancelar y permitir reintento manual. Puede quedar sin enviar una tarea si la app cae entre registrar la intención y transmitirla; no se promete ejecución exactamente una vez sin ACK del agente.
- [x] Añadir una intención de envío persistida y confirmada antes de tocar la PTY, fuera del hilo principal e independiente del debounce/coalescing de snapshots ordinarios.
- [x] Si falla la persistencia o el almacén está en modo de solo lectura, no transmitir. Revalidar sesión, panel, instancia y disponibilidad tras la escritura asíncrona.
- [x] Recuperar toda entrega incierta sin reenvío automático y sin cambiar el destino ni perder el prompt.
- [x] Probar caída antes/después de la escritura y del envío, escritura fallida o bloqueada, cierre/reinicio/cancelación durante la espera y ausencia de confirmación. Comprobar que MainActor sigue respondiendo.
- [x] Ejecutar suite Swift/Python, fixture nativo, builds Debug/Release y revisión automática de seguridad, sin agentes reales ni publicaciones.

#### Tandas posteriores, por prioridad

- [x] Alta antes de release: alinear los scripts locales con CI; probar con ejecutores simulados que un fallo de test/build/firma bloquea el empaquetado y que no se invocan commit, push, rebase o borrado de tags/releases.
- [ ] Alta antes de release: verificar CI hospedado y reglas de rama sobre el commit subido; firma Developer ID, notarización y prueba de actualización Sparkle con app/feed de ensayo. Depende de identidad y configuración de distribución. Esta revisión no comprueba configuración remota ni certificados.
- [x] Media: controles de captura de historial, importación de zsh y borrado de datos, confirmados e implementados en la novena tanda. Respaldos con borrado separado y confirmación.
- [x] Media: FDA opcional y bajo demanda implementado en la décima tanda, con ayuda contextual y sin sondeos globales.
- [ ] Media: medir apertura fría/caliente, latencias de menú/paleta, CPU, RSS y repaints con panel oculto/visible y salida sostenida; verificar visualmente el contenido al reabrir. Corregir únicamente regresiones demostradas.
- [ ] Baja: conciliar el checkbox antiguo de symlinks del menú con las protecciones ya implementadas; no asumir un nuevo bypass. Mantener refactors de constantes y microoptimización de fuzzy match detrás de evidencia de coste.

Implementación prevista: reserva `running` con fase opcional `preparing` antes del guardado, `sent` al transmitir y `uncertain` al recuperar/cancelar una entrega. Se conserva el esquema aditivo y la recuperación conservadora en versiones previas. Una preparación global limita snapshots durables pendientes. El writer serial invalida guardados ordinarios anteriores y confirma cada escritura durable, preservando el orden de los posteriores. Fallos de escritura pausan la entrega automática hasta una nueva acción manual. El reintento lleva el prompt al borrador y requiere pulsar Añadir.

Ajuste de verificación: la primera pasada detectó una aserción antigua que esperaba la tarea cancelada al principio. La retención mueve las finalizadas al final desde la sexta tanda; se corrige la aserción para comprobar la entrega incierta en esa posición, manteniendo las expectativas FIFO de las pendientes. Se añaden casos de múltiples confirmaciones durables y cancelación de 101 tareas activas para conservar la tarea incierta más reciente.

Revisión de UI: `saveSessions()` también se llama al terminar de reordenar pestañas. Se limita `flushSync()` a la llamada explícita de terminación; el guardado de UI solo encola el snapshot. Esto evita esperar una escritura de intención bloqueada mientras se interactúa con las pestañas. No se cambia el flush final al salir.

Ajuste de concurrencia: la comparación contra los logs de la sexta tanda detectó un nuevo warning por recapturar la referencia weak mutable de `self` en una Task. Se captura una referencia fuerte local tras el callback del writer, manteniendo débil la retención mientras espera I/O. Se repite la verificación secuencial antes del commit.

Resultado de la séptima tanda: 252 tests Swift, 14 Python, fixture nativo y builds Debug/Release pasan en secuencia. Sin nuevos warnings frente a la sexta tanda. La intención se confirma en disco antes del único call site de transporte; escrituras anteriores no pueden restituir el estado pendiente. Entregas inciertas canceladas, revisión al borrador y reintento explícito. Fallos de disco pausan la cola y la reanudación manual no reactiva tareas inciertas. Compatibilidad comprobada compilando el modelo del commit anterior. Regresiones de carrera, reserva, múltiples confirmaciones, retención y capacidad con worker bloqueado cubiertas. Seguridad y diff revisados. Commit local autorizado, sin push.


### Octava tanda autorizada: scripts locales de release

El usuario autoriza alinear los scripts locales con CI, eliminar operaciones Git automáticas, propagar errores de firma, verificar tests/build y comitear cambios sólidos. `release.sh` pasa a preparación local: versión y changelog válidos, después build y DMG verificados, sin Git/gh ni publicación. `build-dmg.sh` exige versión explícita y ejecuta la verificación común antes del build con metadatos de versión. Un empaquetador compartido por CI y local firma ad-hoc, verifica bundle y copia, genera/verifica el DMG y solo entonces sustituye el artefacto final. Se conservan los archivos anteriores si falla.

- [x] Regresiones aisladas: inputs malformados, force eliminado, metadatos, orden de verificación, ausencia de Git/publicación y fallos de cada etapa que impiden empaquetar/reemplazar.
- [x] Reescribir los scripts locales como preparación determinista sin mutaciones Git ni publicación, sin omitir tests, con versiones de paquetes del lockfile.
- [x] Compartir empaquetado con CI: firmas y verificación estricta sin supresión de errores, staging temporal y reemplazo tras verificación del DMG.
- [x] Probar los scripts con ejecutores simulados y ejecutar tests Swift/Python, fixture nativo, builds Debug/Release y generación real de un DMG de prueba en una ruta aislada.
- [x] Revisar seguridad, diff y documentación; verificar identidad para el commit autorizado, sin push ni releases.

Resultado de la octava tanda: 252 tests Swift y 24 Python, fixture nativo, builds Debug/Release y build con versión explícita pasan. El empaquetador compartido firma y verifica bundle/copia/DMG sin supresión de errores. Doce fallos inyectados preservan el artefacto anterior y limpian staging; Git/gh ausentes en ambas entradas locales. DMG real de prueba 0.33.1 montado en modo de solo lectura, firma estricta y metadatos correctos; desmontado sin lanzar ni instalar la app. Actionlint 1.7.12, sintaxis Bash y diff correctos, sin nuevos warnings ni coincidencias de secretos sobre 79 archivos. Sin nuevas consultas de datos. README actualizado. Commit local autorizado, sin push ni publicación.


### Novena tanda autorizada: privacidad del historial

El usuario autoriza controles para historial, importación de zsh y borrado, con tests/build y un commit local. Opciones presentadas: tres controles independientes; instalaciones nuevas con captura e importación desactivadas; instalaciones existentes conservan captura de salida y comandos, pero zsh requiere consentimiento nuevo. El usuario confirmó estos valores y el alcance del borrado durante la implementación. Desactivar captura conserva datos previos; borrar historial y comandos desactiva los tres controles, invalida lectores y cancela buffers antes de eliminar archivos. Sesiones, colas, configuración y el historial externo del shell quedan conservados. Respaldos de recuperación requieren una acción separada y confirmación explícita dentro de la app. No se borrarán datos personales durante la verificación.

- [x] Preferencias persistentes e independientes, migración sin importar zsh antes del consentimiento y sin I/O bloqueante en MainActor.
- [x] Probar captura desactivada, importación explícita, cambios de preferencias con trabajo pendiente, escrituras diferidas y resultados obsoletos.
- [x] Borrar historial/comandos con workers seriales, limpiar cachés y rechazar escrituras antiguas; informar errores parciales sin afirmar éxito.
- [x] Borrado separado de respaldos con confirmación, nombres reconocidos, sin seguir enlaces ni recorrer directorios ajenos; conservar sesiones activas y datos externos.
- [x] Controles localizados y confirmaciones accesibles desde ajustes; invalidar paleta, ghost text y visor abiertos.
- [x] Ejecutar tests Swift/Python, fixture nativo, builds Debug/Release, análisis automático de seguridad y revisión del diff; verificar identidad y crear el commit autorizado sin push.

Criterios: toggles conservados al reiniciar; ninguna lectura de zsh con importación desactivada; un import bloqueado no publica ni persiste datos después de cambiar preferencias; después de confirmar borrado no quedan logs/comandos ni buffers que los regeneren; un callback anterior no vuelve a mostrar datos eliminados. Fixtures de symlinks/FIFO/directorios prueban que el borrado nunca elimina destinos externos ni sesiones. Sin consultas de base de datos nuevas.


Revisión de la novena tanda: la primera verificación pasa (266 Swift y 24 Python, Debug/Release y fixture nativo), pero revela avisos nuevos al acceder al nombre de notificación desde workers. Se declara explícitamente no aislado. La revisión del diff detecta que una notificación que solo cambia historial no debe reiniciar la paleta si su token de comandos no cambió; se conserva la carga vigente. Preferencias corruptas con tipo diferente de Data también deben fallar con captura desactivada. Se añaden regresiones y se repite la verificación secuencial después de estos ajustes.


La comparación de avisos detectó que convertir SessionStore en lazy dentro de AppDelegate añadía un aviso de concurrencia preexistente en otro contexto. Se conserva la propiedad let: la migración se espera tanto antes de montar la interfaz/preparar el pool en AppDelegate como antes de restaurar/crear sesiones en SessionStore. Así ningún directorio nuevo del pool puede confundirse con una instalación legacy durante la clasificación. La inicialización notifica cambios y renueva tokens para lectores que existan durante el arranque. Se añaden comprobaciones de caché zsh renovada, desactivar/reactivar sin resucitar buffers y borrado de un respaldo corrupto generado por la persistencia real.


Resultado de la novena tanda: 271 tests Swift (19 nuevos) y 24 Python pasan; fixture nativo y builds Debug/Release secuenciales correctos. Sin nuevos warnings frente a las tandas anteriores. Borrado con datos temporales, errores parciales y trabajadores bloqueados cubierto; preferencias y datos personales no se utilizaron. Reproducción automática de privacidad y auditoría completa correctas. Búsqueda de secretos sobre 85 archivos sin coincidencias; no se introducen consultas de base de datos.

Comparación sintética aislada contra HEAD previo, tres muestras alternadas: mediana de 10.000 comandos 1538,44 ms antes y 1572,37 ms después; 10.000 bloques de historial 53,95 ms y 58,51 ms. Se conservan los límites de 500 comandos y 5 MiB/log, sin I/O nuevo en MainActor. Son muestras de carga artificial, no una medición de latencia gráfica ni una garantía estadística. Las primeras mediciones con compilaciones simultáneas no se usan para concluir rendimiento. Evidencia: `/tmp/notchly-batch9-comparison.json`, `/tmp/notchly-batch9-complete-verification.log`, `/tmp/notchly-batch9-complete-audit.log` y `/tmp/notchly-batch9-security.json`.

Diff y documentación revisados. Identidad global/efectiva y autor/committer comprobados: Eduardo Maldonado <acevedo.eduardo@outlook.com>; sin override local. Commit de la tanda autorizado por el usuario, sin push ni publicación.


### Décima tanda autorizada: permisos de disco bajo demanda

El usuario confirma retirar la solicitud al arrancar y las sondas a Mail/Safari/TCC. Se muestra ayuda dentro de una operación que realmente falla, con Archivos y carpetas primero y acceso completo al disco como opción explícita. No se interpreta texto del terminal o stderr para decidir permisos; no se reinicia la app ni se repiten comandos automáticamente. Los errores Unix ordinarios no deben sugerir FDA y EPERM no se presenta como prueba de que FDA resolverá el bloqueo.

- [x] Separar política testeable de permisos de la presentación AppKit; clasificar NSError estructurado y errores subyacentes con límite, nunca mensajes de texto.
- [x] Eliminar sondeos globales, solicitud de arranque, observador de activación y relanzamiento; sustituir el acceso desde ajustes por ayuda voluntaria sin FDA si no hay error contextual.
- [x] Preservar errno/ruta en operaciones reales de archivos. Exponer ayuda en preview, importación consentida de zsh, historial, borrado y fallos de persistencia/operaciones explícitas con errores estructurados.
- [x] Conservar cancelación, tokens de vigencia y preferencias de privacidad. Reintentar lecturas solo mediante acción explícita; no repetir borrados, Git ni tareas de la cola.
- [x] Regresiones: arranque sin sondas, éxito/sin permiso/error ajeno, EACCES frente a EPERM, errores anidados, ausencia de promoción desde texto, cancelación/resultado obsoleto, importación fallida sin seeding y reintento manual.
- [x] Tests Swift/Python, fixture nativo de ayuda con acciones inyectadas sin abrir Ajustes ni tocar datos protegidos, builds Debug/Release secuenciales y revisión de seguridad/diff/documentación antes del commit autorizado, sin push.

Criterios: ningún acceso a archivos ajenos para detectar FDA; ningún diálogo al arrancar o al recuperar foco; la opción FDA solo existe después de una denegación estructurada compatible con privacidad y se abre mediante un clic explícito. EACCES, ENOENT, ENOSPC, EROFS, cancelaciones y texto controlado por procesos no abren ni sugieren FDA. La UI muestra operación y ruta reales sin leer contenido adicional. Los errores parciales de borrado siguen comunicándose. Se conservan límites de lectura y protección de archivos no regulares. No se experimenta con TCC ni se cambian permisos del equipo durante la verificación.


Revisión de la décima tanda: primera pasada con 287 tests Swift y 24 Python, builds Debug/Release y fixtures correctos, sin nuevos avisos. La revisión detecta dos puntos del flujo real que necesitan cierre: una importación denegada no debe repetirse al abrir otro panel, y el resolver de Cmd+clic no debe confundir metadatos denegados con una ruta inexistente antes de llegar al preview. Se conserva el error y se añade reintento explícito para zsh; se probará la resolución de rutas denegadas y sufijos de línea con metadata inyectada y un directorio temporal sin permisos. Se repite la verificación después de estos ajustes.


Segunda revisión: 290 tests Swift y 24 Python, Debug/Release y ambos fixtures pasan sin avisos nuevos. Se completan dos bordes del reintento: debe funcionar también desde una carpeta ya importada en esta ejecución y debe retirar avisos anteriores al cambiar preferencias. Se conserva errno antes de construir una URL de error durante unlink, con regresión de borrado real denegado que conserva bytes y ruta. La prueba usa únicamente un directorio temporal cuyos permisos se restauran al salir. Se repite la verificación final tras estos cambios.


Resultado final de la décima tanda: 292 tests Swift (21 nuevos), 24 Python y builds Debug/Release correctos en secuencia. Fixture nativo de SwiftTerm y nuevo fixture del presenter real con EN/ES y acciones inyectadas pasan, sin nuevos avisos. Auditoría reproducible completa correcta y búsquedas de seguridad sobre el árbol final. El reintento se limita a lecturas explícitas; no se reinicia la app ni se repiten prompts/Git. No se abrieron Ajustes ni se experimentó con TCC; una validación de concesión real requiere prueba manual/VM y firma estable. No hay nuevas consultas de base de datos. README y auditoría actualizados. Commit local autorizado, sin push.

Revisión final de seguridad: 92 archivos sin coincidencias de secretos, cero sondas FDA en fuentes de la app y cero inferencias de permisos desde texto. Sin consultas nuevas de BD ni avisos nuevos. Evidencia en `/tmp/notchly-batch10-complete-verification.log`, `/tmp/notchly-batch10-complete-audit.log`, `/tmp/notchly-batch10-security.json` y `/tmp/notchly-batch10-review.diff`. Identidad global y efectiva, author y committer comprobados: Eduardo Maldonado <acevedo.eduardo@outlook.com>; sin override local.
