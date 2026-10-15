# Auditoría global de seguridad y rendimiento de Notchly

Fecha: 14 de octubre de 2026. Alcance: fuentes de la aplicación, persistencia local, terminales, archivos, Git, dependencias, scripts de distribución y CI, sobre el árbol de trabajo actual. Se incluyen los cambios previos sin commit de GPU y cola de tareas.

La primera tanda autorizada está implementada: A01, A03, A04, A05, A06, A11 y A13. La segunda tanda corrige A02, A07 y el aplazamiento de detección de A10. La tercera corrige los límites de historial/comandos y cachés de A08, y los accesos bloqueantes de A09. La cuarta corrige A12 y unifica el pegado. La quinta establece el bloqueo explícito de OSC 52, restringe enlaces y vincula confianza al contenido de .notchy.json. La sexta acota la retención de tareas de A08 y comparte tests/builds obligatorios con la release. La séptima persiste la intención antes de enviar y recupera entregas inciertas para reintento manual. La octava alinea los scripts locales de distribución con CI y elimina sus operaciones Git automáticas. La novena incorpora preferencias de privacidad independientes y borrado explícito de historial y respaldos. La décima retira la solicitud global de acceso completo al disco y ofrece ayuda contextual ante denegaciones reales. Developer ID, notarización y mediciones gráficas permanecen pendientes. Los hallazgos y ubicaciones que siguen describen la línea base de la auditoría; el estado actual se resume a continuación.

## Décima tanda: permisos de disco bajo demanda

Flujo confirmado por el usuario: ayuda dentro del error de una operación real, Archivos y carpetas primero y FDA opcional mediante acción explícita. Eliminados el checker global, las lecturas a TCC/Mail/Safari, la petición al arrancar, la comprobación al recuperar foco y el relanzamiento. El menú ahora abre una explicación voluntaria de permisos, con acceso a Archivos y carpetas, sin opción FDA cuando no hay un error contextual. La preferencia antigua `fdaDismissed` queda inerte.

Apple diferencia permisos BSD/ACL de otras protecciones y recomienda inspeccionar el error subyacente de Foundation. `EPERM` también puede proceder de protecciones distintas de FDA, por lo que no prueba que otorgarlo resolverá el problema. [Referencia de Apple DTS](https://developer.apple.com/forums/thread/678819). La política usa NSError estructurado y hasta ocho causas subyacentes; `EACCES` o permisos Cocoa ambiguos ofrecen orientación sobre permisos del archivo, sin FDA. Cancelación, errores de espacio, archivos inexistentes, formatos inválidos y texto de procesos no promueven privilegios.

El botón de ayuda muestra operación/ruta y solo abre URLs constantes de Ajustes tras la selección del usuario. Está disponible en previews, visor de historial, importación consentida de zsh, borrados y avisos acotados de persistencia/checkpoints/worktrees cuando existe un error estructurado. No se infieren permisos de stderr ni del texto del terminal. Los errores Git que solo contienen texto no generan una oferta de FDA.

`BoundedFileIO` y el borrado conservan errno/ruta; el preview no convierte una denegación en fallback externo. Cmd+clic conserva las denegaciones de metadata hasta que la lectura real pueda informar del bloqueo, con sufijos `path:line:col`, nombres literales con dos puntos y rechazo de hosts remotos. Se mantienen lectura acotada, rechazo de tipos no regulares y guardas de cancelación/identidad. Los accesos a metadata/archivos siguen en workers, sin sondeos adicionales de otros recursos.

Importar zsh no marca una carpeta como inicializada si la lectura falla. Una denegación se conserva y bloquea nuevos intentos automáticos desde otras terminales; Reintentar lectura puede actualizar también una carpeta importada previamente. La ayuda se invalida al cambiar preferencias y se revalida al recibir resultados. Abrir Ajustes o volver a la app no reintenta lecturas ni ejecuta comandos.

La carga de sesiones abre el archivo con `O_NOFOLLOW | O_NONBLOCK`, valida tipo regular y propaga la denegación real. Solo ENOENT se interpreta como ausencia: el test con modo `000` obtiene EACCES y conserva los bytes. SessionStore mantiene su modo de solo lectura y su política de pausa de cola ante fallo de persistencia. Borrar sigue requiriendo confirmación y conserva los errores parciales; se captura errno antes de construir la ruta del fallo.

Verificación final: **292 tests Swift (21 nuevos), 24 Python, fixtures nativos de terminal y de ayuda contextual, builds Debug/Release correctos**, sin nuevos warnings frente a tandas anteriores. El nuevo fixture compila el presenter real y L10n con un dominio privado, inyecta presentación/apertura de Ajustes y valida español/inglés, cancelar, selección inválida y apertura fallida sin reintentos. La verificación común y los scripts locales lo exigen: seis etapas de verificación y trece fallos inyectados en la preparación local de release conservan la parada ante errores.

Reproducción: `bash scripts/verify.sh /tmp/notchly-verification`, `python3 docs/file_access_checks_2026_10_14.py` y `python3 docs/audit_checks_2026_10_14.py`. Los tests usan denegaciones Unix reales en directorios temporales, errores de privacidad inyectados y lectores bloqueados. No abren Ajustes, no leen datos protegidos ajenos ni cambian TCC. La concesión real de permisos y la navegación de Ajustes quedan para una prueba manual o VM con identidad de distribución estable; los fixtures no la simulan como una concesión efectiva.

## Novena tanda: privacidad del historial

Política confirmada por el usuario: tres controles independientes para guardar salida del terminal, recordar comandos e importar `~/.zsh_history`. Instalaciones nuevas con los tres apagados; instalaciones existentes conservan salida y comandos, pero deben activar de nuevo zsh. Preferencias persistentes en UserDefaults; datos corruptos o de tipo inesperado fallan con captura desactivada. La migración se ejecuta fuera del hilo principal antes de restaurar/crear sesiones y preparar terminales. Los ajustes están en Ajustes > Privacidad del historial, en español e inglés.

Desactivar conserva archivos anteriores y descarta buffers pendientes. Cada ámbito tiene su propio token: cambios de captura de salida no invalidan una carga vigente de comandos. Los workers seriales rechazan tareas iniciadas con tokens antiguos y revalidan después de lecturas bloqueadas. Paleta, ghost text y visor invalidan sus resultados al cambiar el token; aceptar una sugerencia también comprueba su vigencia. El autocompletado limpia su caché al borrar.

Borrar historial y comandos requiere confirmación. Primero desactiva y persiste los tres controles, bloquea nuevas lecturas/importaciones durante el borrado, cancela timers, descarta buffers/cachés y elimina los logs UUID y archivos de comandos SHA-256 reconocidos. Espera ambas colas y el vaciado del ranker antes de completar. Intenta ambos almacenes aunque uno falle y comunica errores parciales. Las preferencias continúan apagadas tras un fallo o reinicio. Una escritura que ya empezó puede terminar antes de que su worker atienda el cambio de preferencias; el borrado espera ese worker antes de eliminar sus archivos.

Sesiones, tareas/prompts, configuración, historial externo del shell y salida visible del terminal se conservan. Los respaldos de recuperación tienen otra acción con confirmación; su borrado se ordena en el mismo worker de persistencia para no competir con una recuperación. El borrado enumera y hace unlink sobre el descriptor del directorio, comprueba propietario, no sigue symlinks de entrada/directorio raíz y no elimina subdirectorios recursivamente. Nombres ajenos se conservan. No es un restablecimiento completo de la aplicación ni un borrado de copias externas del sistema.

Regresiones aisladas: valores nuevos/legacy/reinicio, preferencias inválidas, permisos de importación, captura independiente, revocación durante lectura bloqueada, descarte de buffers al desactivar/reactivar, renovación de caché zsh, descarte de callbacks ya despachados al hilo principal, caché del ranker vacía, error parcial, directorios/symlinks/FIFO y borrado de respaldos reales. Los fixtures no usan historial ni preferencias personales. La reproducción automática añade `PRIVACY_ERASE_STAYS_DISABLED=true; CACHE_EMPTY=true; ZSH_SOURCE_PRESERVED=true`. Las vistas se compilan con la app; no se ejecutó una interacción manual de SwiftUI sobre los datos personales.

Verificación final: **271 tests Swift (19 nuevos), 24 Python, fixture SwiftTerm real y builds Debug/Release correctos**. Sin nuevos avisos frente a las tandas anteriores ni coincidencias de secretos sobre 85 archivos. Sin nuevas consultas de base de datos. La comparación aislada con HEAD previo conserva límites y orden de magnitud: medianas de tres muestras para 10.000 comandos 1538,44 ms antes y 1572,37 ms después; para 10.000 bloques de historial 53,95 ms y 58,51 ms. No sustituye mediciones gráficas con Instruments. No se borraron datos personales ni se lanzó la app durante los tests.

## Primera tanda de correcciones

| Cambio | Verificación |
| --- | --- |
| Sparkle 2.10.0 como versión mínima y en el lockfile | El framework incluido en el bundle Debug identifica 2.10.0; SwiftTerm 1.12.0 y argument-parser 1.7.1 se conservaron |
| Sesiones, archivos temporales y backups privados | Regresiones de directorio `0700`, archivos `0600`, reescritura, recuperación sin colisión y rechazo de symlinks |
| Versiones incompatibles protegidas | Se rechazan incluso si cambia el esquema del payload, se conservan los bytes y SessionStore evita persistir sobre un almacén que no pudo cargar |
| Checkpoints en el directorio del proyecto | Tests con proyecto raíz y proyecto anidado, aunque cambie el cwd de la sesión; todos los callers usan el contexto estable |
| Descarte de worktrees por identidad estable | Validación de contención, repo y rama; tests de cambio de cwd, symlink, identidad incorrecta y fallo de eliminación que no borra rama |
| Runner compartido para Git | stdout y stderr simultáneos de 2 MiB, stderr en éxito, salida limitada, fallo, timeout, cancelación y argumentos literales sin shell |
| Appcast mediante nodos XML | Reemplazo de primera/intermedia/última versión, orden, idempotencia, creación, atributos escapados y rechazo de DTD y entidades sin sobrescribir |

Verificación final del 14 de octubre de 2026: **152 tests Swift, cero fallos; cinco tests Python, cero fallos; builds Debug y Release correctos**. Se instaló Metal Toolchain 27A266a para completar la compilación. No hay nuevos mensajes de warning frente al build de la línea base. No se hicieron commits ni operaciones Git de escritura durante la ejecución de la tanda.

La validación del descarte mantiene cuatro llamadas al ejecutor simulado tanto con un listado pequeño como con 50 entradas adicionales. Se comprobó el formato real `worktree list --porcelain -z` con una operación de lectura. El patrón de 2N procesos del menú, documentado en A09, sigue pendiente y no fue ampliado por esta tanda.

La revisión automática incluyó tests negativos de seguridad, comprobación de versiones resueltas, búsqueda de secretos sobre 62 archivos y Bandit sobre el script de appcast. La búsqueda por patrones no encontró coincidencias. Bandit mantiene B405 y dos B314 por uso de ElementTree: una alerta baja y dos medias. El flujo ahora rechaza DTD y declaraciones de entidades antes de parsear y los tests comprueban que ese rechazo conserva el feed; las alertas no se ocultaron ni se suprimieron. No se incorporó una dependencia Python para esta protección.

Las operaciones Git destructivas se verificaron con un ejecutor inyectado que registra argumentos, rutas y errores, sin crear commits ni borrar worktrees reales. La interacción gráfica y el ciclo completo de actualización de Sparkle quedan fuera de estas pruebas. El runner limita cada comando a 30 segundos y retiene hasta 4 MiB por stream; esas cotas sustituyen la espera indefinida. Sus señales de cancelación se dirigen al proceso lanzado.

## Segunda tanda: entrega segura de prompts

La cola solo admite agentes administrados por Notchly, iniciados desde sus menús, marcadores de proyecto o comandos reconocidos. El agente se ejecuta directamente en una PTY nueva, sin un shell interactivo que pueda recibir la siguiente tarea cuando termine. El entorno de login se resuelve en un proceso separado con un comando fijo, timeout y salida acotada; ese proceso nunca recibe prompts. Se admiten binarios nativos y scripts con intérprete Node/Bun. Los wrappers de shell y comandos no reconocidos quedan fuera de la cola.

| Cambio | Verificación |
| --- | --- |
| Proceso y destino comprobados justo antes del envío | Identidad del ejecutable mediante `proc_pidpath`, grupo de foreground de la PTY, instancia del terminal y panel vinculado a la tarea |
| Disponibilidad conservadora | Prompt vacío en la fila del cursor, bracketed paste activo, ausencia de trabajo o diálogo de permiso y estabilidad; drafts, procesos detenidos y estados desconocidos bloquean la entrega |
| Una tarea en curso por sesión | FIFO conserva el panel original; el envío consume la disponibilidad y una respuesta cambiante reinicia la espera de tres segundos |
| Recuperación independiente de notificaciones | Tareas breves, cancelación inmediata, cambio de foco, callback de instancia anterior y restauración de tareas en curso cubiertos |
| Cierre y reemplazo de terminal | Se invalida la instancia, se termina el proceso y se cancelan tareas del panel cerrado; los callbacks antiguos no actualizan un terminal nuevo |
| UI de cola y lanzamiento | Terminales comunes no admiten tareas; el borrador se conserva si no se acepta; los menús no reemplazan un agente ocupado ni un job en foreground |
| Detección durante salida continua | La evaluación se agrupa cada 150 ms sin mover su plazo al recibir otro bloque; los timers de confirmación solo existen mientras hay disponibilidad candidata |

Verificación final: **163 tests Swift y nueve tests Python, cero fallos; builds Debug y Release correctos**. Los cuatro tests Python nuevos ejercitan PTYs reales con `/bin/cat` y `/bin/sh`, utilizando el comprobador de procesos de producción compilado en un ejecutable temporal. Comprueban rechazo de un shell con prompt imitado, identidad incorrecta, recepción literal de pegado multilínea y ausencia de un shell después de salir el proceso. Los otros cinco tests Python conservan la cobertura del appcast. La resolución de los ejecutables locales de Claude y OpenCode también pasó con el entorno real de login, sin arrancar agentes ni enviarles prompts.

La revisión automática de 58 archivos Swift/Python no encontró coincidencias de los patrones de secretos buscados. Se comprobaron el destino ligado al panel, la ausencia de entrega diferida al shell y los guards de instancia. `git diff --check` pasa. Los builds no incorporan mensajes nuevos de warning frente a la primera tanda. No se agregó acceso a base de datos ni queries por elemento. El coste de resolver el entorno ocurre al abrir un agente, no por cada tarea. A08 y A09 conservan sus reproducciones pendientes y no se ampliaron en esta tanda.

Límites: los tests unitarios no montan SwiftUI ni SwiftTerm. Las pruebas de PTY verifican el proceso y el transporte con fixtures, sin una conversación real con Claude/OpenCode. La disponibilidad sigue siendo una inferencia sobre el TUI, no un protocolo de ACK del agente. Un cambio de interfaz no reconocido bloquea la cola. `running` indica que el transporte aceptó el envío; no garantiza recepción o ejecución exactamente una vez. La restauración cancela tareas persistidas en curso y tareas antiguas sin panel; conserva las pendientes vinculadas a un panel. La persistencia mantiene su debounce, por lo que una caída antes de guardar el estado de envío puede recuperar el último estado persistido. Garantizar entrega exactamente una vez requiere un protocolo con el agente y persistencia coordinada. Se confía en los ejecutables instalados en el PATH del usuario, igual que al lanzar el agente manualmente.

No se hicieron commits ni operaciones Git de escritura. La evidencia de esta tanda queda en `/tmp/notchly-batch2-tests-final.log`, `/tmp/notchly-batch2-python-final.log`, `/tmp/notchly-batch2-debug-final.log`, `/tmp/notchly-batch2-release-final.log`, `/tmp/notchly-batch2-security.json`, `/tmp/notchly-batch2-login.log` y `/tmp/notchly-batch2-audit.log`.

## Tercera tanda: límites y acceso asíncrono a datos

Se mantienen los límites existentes de 5 MiB por log y 500 comandos por carpeta. El usuario eligió excluir del almacenamiento y autocompletado los comandos mayores de 16 KiB, sin truncarlos ni modificar su ejecución. La importación de zsh sigue activa y la retención visible de tareas no cambió.

| Cambio | Criterio demostrado |
| --- | --- |
| Rotación de historial en cada flush | El log no supera 5 MiB al terminar el flush; si crece, se conserva una cola de hasta 3 MiB, incluso sin saltos de línea. No se lee el archivo entero para rotar |
| Lecturas y escrituras privadas | Descriptores para archivos regulares, rechazo de FIFO y symlinks, lectura por ventana y escritura atómica con temporal `0600`; directorios `0700` con verificación de propietario |
| Retención de comandos | 500 tras carga, importación, registro y guardado; orden por frecuencia y recencia, sin truncar texto. Entradas con controles de terminal se omiten y los contadores no desbordan |
| Lectura de zsh | Como máximo los últimos 2 MiB, hasta 500 comandos válidos; se descarta una línea inicial cortada. No se carga el historial completo |
| Cachés de comandos | Hasta 32 directorios y un presupuesto de 8 MiB por caché y por conjunto de guardados pendientes, calculado con texto y un coste por entrada. Las claves equivalentes se normalizan en el worker |
| Caché del ranker | Hasta 2.048 entradas y 2 MiB de texto; los resultados de ranking existentes siguen pasando los tests |
| Estado de importación | Un identificador de ejecución en cada archivo evita una colección creciente de directorios en memoria y conserva borrados tras evicción durante la misma ejecución |
| Paleta y autocomplete | Carga asíncrona; la paleta indica carga y no ejecuta una selección incompleta. El ranking trabaja en su actor y rechaza resultados de otro panel, entrada o directorio |
| Menús de checkpoints | Snapshot en segundo plano, refs parseadas una vez y agrupación por repositorio Git común, incluidos worktrees; acciones deshabilitadas hasta disponer de datos válidos |
| Operaciones de worktree | Creación y descarte fuera de main, con exclusión por sesión y cierre solo tras éxito sobre la identidad capturada |
| Arranque, OSC 7 y rutas | Configuración leída antes de pedir confianza, validación de shell en segundo plano y guards de solicitud/generación. OSC 7 conserva como máximo una validación activa y una pendiente; las rutas no usan un cwd pendiente |
| Sesiones | Lectura y escritura en cola serial, como máximo un snapshot pendiente, rechazo de versiones futuras y flush al terminar. Sesiones solicitadas durante la carga se conservan al incorporar las restauradas |
| Otros accesos de UI | Inspección de carpetas arrastradas, rutas de clic/menú y comprobaciones de Full Disk Access fuera de main; los resultados obsoletos no modifican el panel nuevo |

Verificación: **187 tests Swift y nueve tests Python, cero fallos; builds Debug y Release correctos, sin nuevos mensajes de warning**. Se añadió una prueba con lectura de disco detenida por un semáforo para demostrar que el MainActor puede seguir ejecutándose. Las pruebas negativas cubren versiones incompatibles, FIFO, symlinks de archivos y de raíces de almacenamiento, comandos sobredimensionados, escape de terminal, evicción, borrado, reapertura y callbacks obsoletos. Los tests de PTY y de appcast de las tandas anteriores también pasan.

### Comparación con fixtures

| Caso | Antes | Después |
| --- | --- | --- |
| Importación del fixture de zsh | 1.154 comandos | 500 comandos |
| Un append de 6 MiB sin newline | Log de 6.291.456 bytes | Log de 3.145.728 bytes |
| Ranker con 10.000 comandos distintos | 10.000 entradas retenidas | 1.808 entradas, por debajo del máximo de 2.048 |
| Menú con 1/10/50 sesiones compartiendo repo | 2/20/100 llamadas Git | 2/2/2 llamadas Git |
| 50 worktrees con un Git común | Lectura por sesión | Dos llamadas Git para el conjunto |
| 10.000 snapshots mientras se bloquea la escritura | No había coalescing del worker | Dos escrituras: la activa y el último snapshot |

En el benchmark compilado con `-O`, 1.000 y 10.000 registros conservan 500 comandos y usan 37.500/38.000 bytes de presupuesto de caché. La ejecución y guardado tarda aproximadamente 100/1.543 ms en este fixture. Para 1.000/10.000 bloques de historial de 1 KiB, el log termina en 1.024.000/3.850.240 bytes y tarda aproximadamente 2,7/58,5 ms.

Con una demora artificial de 2 ms por llamada Git, el menú de 50 sesiones pasa de aproximadamente 255 ms a 5,7 ms en el backend simulado. No es una medición de Git real ni de latencia de AppKit. El ranker conserva menos memoria pero su corrida de 10.000 operaciones tarda 4,55 ms antes y 5,76 ms después; no se afirma una mejora de CPU del ranker a partir de una muestra. El coste y la cantidad de consultas de Git quedan constantes al aumentar sesiones y worktrees de un mismo repositorio. La inspección de rutas ocurre una vez por directorio distinto, fuera de main; no hay base de datos ni ORM en este flujo.

También se ejecutó el snapshot contra el repositorio real, con una allowlist limitada a `rev-parse` y `for-each-ref`: dos llamadas de lectura y detección correcta del repositorio. La creación y eliminación de worktrees siguen verificándose con ejecutores inyectados, sin crear commits ni modificar worktrees reales.

Reproducciones: `python3 docs/audit_checks_2026_10_14.py` y `python3 docs/performance_checks_2026_10_14.py`. El segundo acepta `--baseline <directorio>` con fuentes anteriores para comparar, sin cambiar el código de la app. La captura de referencia de esta sesión está en `/var/folders/6g/xf0x7cdd6ds_bb0ywsx0vgtw0000gn/T/notchly-batch3-baseline-de6lvh3d`.

La revisión automática examinó 63 archivos Swift/Python, sin coincidencias de los patrones de secretos buscados. Comprobó carga asíncrona, ausencia de colecciones ilimitadas de seeding, lectura acotada del historial, worker de sesiones y consultas del menú fuera de main. `git diff --check` pasa. No se agregó acceso a base de datos ni un N+1 de consultas. La política de tareas de la cola, los previews de A12 y las decisiones sobre OSC 52, URLs y renovación de confianza siguen pendientes.

Límites: no se midieron FPS, latencia gráfica, RSS ni almacenamiento de red con Instruments. Los presupuestos de caché son cotas de texto/entradas y no una medición exacta de RAM del proceso, que también incluye metadatos, snapshots y buffers transitorios. La sincronización al terminar la aplicación se mantiene para drenar las escrituras. Los guards de solicitudes descartan resultados obsoletos; no interrumpen syscalls ya bloqueados en un filesystem. La cola de prompts mantiene los límites de ACK y crash descritos en la segunda tanda.

Evidencia: `/tmp/notchly-batch3-tests-final.log`, `/tmp/notchly-batch3-python.log`, `/tmp/notchly-batch3-debug-final.log`, `/tmp/notchly-batch3-release-final.log`, `/tmp/notchly-batch3-performance.json`, `/tmp/notchly-batch3-before.log`, `/tmp/notchly-batch3-after.log`, `/tmp/notchly-batch3-real-git-read.log` y `/tmp/notchly-batch3-security.json`. No se hicieron commits ni operaciones Git de escritura.

## Cuarta tanda: pegado y previews

Cmd+V y el menú contextual usan el mismo override de `paste(_:)` y la misma política pura. Se eliminan controles C0/C1 salvo tab y LF, se conservan espacios y Unicode, y se añade un único par de delimitadores si el terminal habilitó bracketed paste. El pegado manual no añade Enter. La cola comparte el framing y mantiene su envío explícito con Enter, sujeto a las puertas de la segunda tanda. Con bracketed paste desactivado, las líneas siguen teniendo el comportamiento normal del shell; no se promete protección que ese modo no ofrece.

| Caso | Antes | Después |
| --- | --- | --- |
| Cmd+V y menú contextual | Saneamiento y framing distintos | Misma política, sin delimitadores inyectables ni envío adicional |
| FIFO, dispositivos, directorios y symlinks finales | Bastaba que la ruta existiera; posible lectura bloqueada | `O_NONBLOCK`, `O_NOFOLLOW` y `fstat` exigen un archivo regular |
| Lectura de archivo creciente | `Data(contentsOf:)` sin límite de bytes | Bloques de hasta 64 KiB, máximo 5 MiB y detección de crecimiento sobre el límite |
| Imagen comprimida pequeña con dimensiones grandes | Decodificación sin límite de píxeles | Metadatos antes de decodificar, máximo 16.000.000 píxeles, primer frame y transformación de orientación |
| Preview reemplazado, cancelado o cerrado | Worker detached podía publicar o abrir otra app | Cancelación propagada, token vigente, epoch y solicitud actual antes de mostrar, abrir o cerrar |
| Resaltado diferido de línea | Podía desplazarse con un callback anterior | Token del render y desmontaje invalidan el callback; cambiar línea del mismo texto se refleja |

Cada apertura tiene un UUID nuevo, incluso al reabrir el mismo archivo y línea. El contenido visible y el botón de apertura se vinculan a ese UUID, de modo que una solicitud nueva no muestra el resultado anterior antes de iniciar su carga. Una tarea cancelada o de otra solicitud tampoco puede invalidar la carga vigente al arrancar.

Los bytes de imágenes se leen desde el descriptor validado y ImageIO trabaja sobre esos bytes, sin reabrir la ruta para la decodificación. Los errores de acceso y tipos rechazados cierran el preview sin fallback externo. Los archivos regulares grandes o de formato no soportado conservan la apertura externa solo para la solicitud vigente. El botón de apertura manual permanece deshabilitado durante la carga.

Verificación final: **207 tests Swift y nueve tests Python, cero fallos; builds Debug y Release correctos, sin nuevos mensajes de warning**. Los 20 tests Swift nuevos comprueban controles y framing, lectura exacta de 5 MiB, crecimiento tras `fstat`, cancelación entre bloques y del padre, FIFO, dispositivos, symlinks, UTF-8, fallback, dimensiones con overflow y resultado obsoleto al cerrar/reabrir. Un PNG válido de 4001 x 4000 píxeles pesa menos de 5 MiB y se rechaza antes de decodificar por superar el límite de píxeles. Se sustituyó un primer fixture BMP incompleto que ImageIO rechazaba antes de exponer metadatos, sin reducir el criterio del test.

La revisión automática de 65 archivos Swift/Python no encontró coincidencias de patrones de secretos. Comprobó la ruta común de pegado, lectura regular, cancelación, orden de validación y guards antes de la apertura externa. `git diff --check` pasa. No se agregó base de datos ni consultas por elemento. La reproducción `python3 docs/audit_checks_2026_10_14.py` ahora cubre cuatro tipos rechazados, texto conservado, fallback regular, cierre, reemplazo, cancelación y framing, además de las regresiones anteriores.

Límites: los tests del target no montan SwiftUI/SwiftTerm ni simulan Cmd+V en una ventana real. Cubren las políticas y el loader de producción; los builds verifican la integración nativa y las pruebas de PTY mantienen la cobertura de transporte. La cancelación se comprueba entre bloques y fases, pero no puede interrumpir una syscall o llamada de ImageIO que ya esté ejecutándose. El máximo de píxeles acota la imagen resultante, no todo el RSS ni los buffers internos del decoder. La apertura externa usa una ruta mediante Launch Services; no fija la identidad del archivo si otro proceso lo reemplaza después de la lectura. Las decisiones de OSC 52, URLs, confianza y distribución quedan fuera de esta tanda.

Se revisó el diff acumulado de las cuatro tandas y sus dependencias, incluida la política GPU opt-in y la integración existente de cola y acciones del notch. La identidad efectiva de autor y committer es `Eduardo Maldonado <acevedo.eduardo@outlook.com>`; la configuración local no reemplaza el valor global. El usuario autorizó guardar los cambios verificados en un commit, sin push.

Evidencia: `/tmp/notchly-batch4-tests-final.log`, `/tmp/notchly-batch4-python.log`, `/tmp/notchly-batch4-debug-final.log`, `/tmp/notchly-batch4-release-final.log`, `/tmp/notchly-batch4-audit.log`, `/tmp/notchly-batch4-security.json` y `/tmp/notchly-batch4-review.diff`.

## Quinta tanda: OSC 52, enlaces y confianza por contenido

El usuario confirmó bloquear OSC 52 y permitir únicamente http, https y mailto. La aprobación de configuración se renueva cuando cambian los bytes de `.notchy.json`. Se mantienen copia manual, navegación local explícita y terminales ya ejecutándose.

| Control | Verificación |
| --- | --- |
| OSC 52 bloqueado antes del decoder | Handler de código 52 registrado antes de iniciar el proceso, incluidos terminales del pool. El adaptador tampoco reenvía `clipboardCopy` al delegado original |
| Delegado real de enlaces | Adaptador instalado y retenido por cada vista, con referencia débil al delegado original. Reenvía teclado, resize, título, directorio, scroll, rango, bell e iTermContent |
| URL permitidas | Solo http/https con host válido y mailto con destinatario. Máximo 16 KiB; rechazo de controles literales/codificados, credenciales, puertos inválidos y esquemas no permitidos |
| Gesto y destino | Cmd con evento de clic, misma ventana y terminal registrado vigente. Sin fallback al delegado que abre cualquier URL |
| Rutas locales | La detección sin esquema comparte validación. URLs de archivo del menú se convierten a rutas locales y rechazan autoridades remotas |
| Confianza y rechazo | Diccionarios separados de ruta canónica a SHA-256. La huella corresponde al mismo snapshot que se decodifica y se presenta; no se aprueban automáticamente las listas antiguas |
| Cambio de versión | Command, shell, env, campos desconocidos y formato alteran la huella. Rechazar una versión silencia únicamente esa versión y elimina la aprobación anterior |
| Diálogo y concurrencia | Relectura acotada tras decidir, igualdad de ruta/huella/config e identidad vigente antes de guardar o aplicar. Cancelación, cambio de archivo/destino y cierre invalidan el resultado. Un diálogo activo impide modales anidados; otra apertura no confiable usa valores por defecto |

Verificación: **228 tests Swift y nueve tests Python, cero fallos; builds Debug y Release correctos, sin nuevos mensajes de warning**. Se añadieron 21 tests Swift con archivos y UserDefaults aislados. Cubren protocolos, Unicode, espacios codificados, localhost/IPv6, credenciales, controles, tamaño, gesto, aislamiento entre proyectos, aliases canónicos, cambios durante el diálogo, configuración inválida, revocación, rechazo, legacy, cancelación y concurrencia.

La creación del terminal reutiliza la comprobación de vigencia antes del diálogo y después de sanear la configuración: el panel debe seguir en el modelo, despierto y con la misma generación. Una regresión elimina, reinicia o duerme la sesión durante la aprobación y comprueba que no se aplica ni persiste confianza.

El fixture `python3 docs/terminal_security_checks_2026_10_14.py` compila el adaptador de producción contra el módulo SwiftTerm del build Debug. El núcleo sin handler emite un callback OSC 52 al spy; con el handler no emite ninguno tras 2.000 mensajes, fragmentación byte a byte, terminación ST, reset, controles C1 y consulta. Otros OSC de título/directorio siguen funcionando. También comprueba el callback de vista denegado, los tres esquemas permitidos, las negativas de URL y ocho callbacks reenviados con sus datos. Una PTY real con `/bin/cat` verifica envío de texto y resize a 100 x 40. El fixture no abre apps externas ni utiliza el portapapeles del sistema.

Esta prueba corrigió una interpretación de la auditoría inicial: el núcleo OSC 52 de SwiftTerm 1.12.0 para macOS no reenviaba su callback al delegado de portapapeles de vista. Por tanto, no se presenta el bloqueo como corrección de una sobrescritura del portapapeles demostrada en esa versión. El control ahora es explícito y anterior al decoder, conforme a la política elegida. También se corrigió el punto de integración de enlaces: el método anterior del manager no pertenecía al protocolo que los recibía.

La revisión automática examinó 71 fuentes Swift/Python, incluyendo los scripts de evidencia, sin coincidencias de patrones de secretos. Comprobó instalación en ambos inicializadores, propiedad del adaptador, handler OSC 52, ausencia de fallback de clipboard/enlaces, hash de bytes y revalidación antes de persistir decisiones. `git diff --check` pasa. No se añadieron consultas a base de datos ni I/O por variable de entorno: el snapshot se lee una vez al inspeccionar y otra tras el diálogo antes de persistir; las decisiones ya conocidas requieren una lectura. La reproducción de las cuatro tandas anteriores también pasa.

Límites: la cancelación y revalidación descartan resultados; no interrumpen syscalls ya ejecutándose. Los frames OSC pueden seguir ocupando el buffer del parser antes de llegar al handler; esta tanda controla acceso al portapapeles, no todo el RSS del parser. La allowlist regula el lanzamiento de enlaces por la app, no redirecciones de un navegador ni el comportamiento de un cliente de correo. La confianza fija el contenido JSON inspeccionado, no congela el resto de archivos del proyecto. Se renueva al abrir/reiniciar un terminal; cambiar el archivo no reinicia procesos activos. Los tests de gesto comprueban la política y el fixture nativo usa callbacks controlados, sin automatización de clics en una ventana de la app.

Evidencia: `/tmp/notchly-batch5-tests-final.log`, `/tmp/notchly-batch5-python.log`, `/tmp/notchly-batch5-debug-final.log`, `/tmp/notchly-batch5-release-final.log`, `/tmp/notchly-batch5-native-final.log`, `/tmp/notchly-batch5-audit.log`, `/tmp/notchly-batch5-security.json` y `/tmp/notchly-batch5-review.diff`. Permanecen pendientes la retención de tareas, distribución/CI y las mediciones gráficas de la auditoría global.

## Sexta tanda: retención de tareas y CI

Los límites confirmados se aplican por sesión: 100 pendientes, una en curso, las últimas 100 finalizadas (completadas o canceladas), 64 KiB UTF-8 por prompt y 4 MiB de texto retenido entre todas ellas. La aceptación valida antes de mutar: un rechazo conserva la cola, no envía ni persiste la nueva tarea y mantiene el borrador. El panel muestra el motivo. Se descarta primero el historial finalizado antiguo para liberar bytes; nunca se expulsa una tarea activa para aceptar otra. Las tareas recién finalizadas se mueven al final del historial antes de aplicar retención.

La decodificación conserva candidatos acotados mientras recorre tareas, prioriza una tarea en curso válida y las primeras pendientes que caben, y usa el espacio restante para el historial reciente. Rechaza prompts mayores del límite, vacíos y IDs duplicados entre los candidatos retenidos. Conserva IDs, panel e instancia del agente. Las tareas en curso se cancelan al restaurar y no se reenvían. Si la normalización o esa cancelación van a retirar tareas, primero se respalda el archivo original completo o el blob legacy en `sessions.queue-recovery-UUID.json`, dentro del directorio privado de sesiones, con permisos `0600` y directorio `0700`. Se devuelve la ubicación para mostrarla en el panel. El fallo del respaldo se propaga y SessionStore conserva el almacén sin escrituras. Los tests comparan los bytes originales y del respaldo antes y después del guardado normalizado.

`scripts/verify.sh` ejecuta de forma secuencial tests Swift, tests Python, build Debug, fixture nativo de SwiftTerm y build Release. Usa las versiones del lockfile y aborta ante cualquier error. El workflow reutilizable se ejecuta en PRs/main y como dependencia de la release de un tag. Se fija Xcode 26.3, disponible en el [runner oficial macOS 15](https://github.com/actions/runner-images/blob/main/images/macos/macos-15-Readme.md), y se instala [Metal Toolchain mediante xcodebuild](https://developer.apple.com/documentation/Xcode/downloading-and-installing-additional-xcode-components). Las Actions se fijan por SHA a checkout 7.0.1 y upload-artifact 7.0.2, con credenciales Git desactivadas y permiso de lectura en la validación. Solo el job de publicación tiene permiso para crear la release.

La release vuelve a compilar con versión validada del tag, exige firma ad-hoc válida del bundle completo y conserva EdDSA. La clave temporal usa `umask 077` y limpieza con trap. Los valores de metadatos entran por variables de entorno. El appcast se genera y sube como artefacto durante 30 días antes de crear la release; el usuario debe revisarlo y comitearlo para actualizar el feed. Se eliminó el commit/push del bot. No se publicó una release ni se usó la clave real durante esta verificación.

Verificación: 241 tests Swift, 14 tests Python, builds Debug/Release y fixture nativo correctos. La suite incluye 10.000 finalizaciones, límites por bytes UTF-8, rechazo atómico, FIFO, presupuesto compartido, restauración, backups privados y errores. Las pruebas de CI inyectan un fallo en cada uno de los cinco pasos, comprueban que no se ejecutan los posteriores, verifican el grafo de publicación y rechazan tags malformados sin evaluar su texto como shell. Actionlint 1.7.12 y `bash -n` pasan. Firma y verificación estricta del bundle probadas en una copia temporal. Con Xcode 27 aparecen avisos `missing creator for mutated node` del bundle de recursos SwiftTerm, también desde DerivedData limpio; no son errores de compilación y no se silenciaron. Revisión automática por patrones sobre 76 archivos sin secretos detectados; sin nuevas consultas de datos ni N+1.

Límites: 4 MiB corresponde al texto retenido por cola, no al RSS total de la aplicación, el borrador, snapshots de persistencia o la memoria transitoria de JSONDecoder al leer un archivo antiguo. Los respaldos conservan intencionadamente los datos originales y requieren limpieza manual después de recuperar lo necesario. Las colas legacy no tienen fecha de finalización; su orden persistido determina el historial reciente. Las ejecuciones locales usan Xcode 27.0; Xcode 26.3 en el runner y la ejecución hospedada de GitHub se verificarán al subir estos cambios. Para impedir merges sin verificación hace falta configurar el check `verify` como obligatorio en las reglas de la rama; el YAML por sí solo no configura protección de ramas. La release sí depende expresamente de verificación exitosa. Developer ID y notarización siguen pendientes de identidad de distribución.

Evidencia: `/tmp/notchly-batch6-verification-final.log`, `/tmp/notchly-batch6-python-final.log`, `/tmp/notchly-batch6-clean-verification.log`, `/tmp/notchly-batch6-audit.log`, `/tmp/notchly-batch6-actionlint.log`, `/tmp/notchly-batch6-codesign.log`, `/tmp/notchly-batch6-security.json` y `/tmp/notchly-batch6-review.diff`.

## Séptima tanda: intención persistida antes del envío

Se cerró la ventana de la segunda tanda en la que una caída después del envío podía recuperar la misma tarea como pendiente. `TerminalSession.prepareQueuedDelivery` reserva el primer prompt como `running` con fase `preparing`, panel, instancia y generación. SessionStore encola inmediatamente un snapshot completo en el worker serial y solo evalúa el envío al recibir una confirmación de escritura correcta. Los campos de fase son opcionales y el estado persistido sigue usando los valores anteriores: no cambia la versión del esquema.

La confirmación durable queda fuera del debounce y nunca se agrupa con otra confirmación. `SessionFileStore.saveDurably` invalida el trabajo ordinario anterior todavía pendiente y ordena las nuevas escrituras detrás de la intención. Cada drenaje normal tiene una identidad: un callback obsoleto no puede tomar un snapshot posterior y ejecutarlo antes de esa intención. Se conserva como máximo una preparación global de entrega en producción, además del guardado normal agrupado. Un test con 10.000 snapshots mientras el disco está detenido confirma el orden: escritura antigua activa, intención durable y último snapshot posterior. Otro test confirma que dos escrituras durables reciben dos confirmaciones ordenadas.

Después de escribir se revalidan la sesión, generación, presencia del panel, instancia del agente, proceso, foreground, modo de pegado, prompt vacío y disponibilidad. La fase cambia a `sent` antes del transporte, consumiendo la preparación para impedir una segunda invocación del mismo callback. Un cierre, sleep, reemplazo, cancelación, terminación de la app o cambio de disponibilidad impide transmitir. Una notificación de finalización no puede completar una preparación que todavía espera disco.

Toda tarea que se restaura como `running` pasa a cancelada con entrega `uncertain`. El prompt sigue visible con un aviso; Revisar para reintentar solo lo copia al borrador y exige después Añadir para crear una tarea nueva. Los fallos de persistencia no transmiten y pausan el avance automático. Reanudar vuelve a intentar las pendientes intactas, sin reactivar tareas inciertas, y funciona aunque haya 100 pendientes. Un fallo de transporte también deja la tarea incierta. La cancelación masiva conserva la entrega incierta como la más reciente antes de aplicar el límite de historial. La lista es desplazable para acceder a esos avisos y acciones.

El guardado de reordenación de pestañas solo encola I/O. El flush síncrono se conserva exclusivamente en `applicationWillTerminate`, que además bloquea nuevas entregas antes de guardar y drenar. Una escritura lenta de intención no introduce esperas de disco en esa interacción de UI.

Verificación: 252 tests Swift y 14 Python, fixture nativo de SwiftTerm y builds Debug/Release correctos. Los once tests nuevos cubren intención en disco antes del transporte, caída antes/después del envío omitiendo deliberadamente el guardado posterior, confirmaciones repetidas/obsoletas, múltiples escrituras, fallo de disco, transporte rechazado, cancelación de 101 tareas activas y revalidación completa después del guardado. El worker bloqueado permite que MainActor siga ejecutándose. El fixture de auditoría confirma `QUEUE_CRASH_DOES_NOT_REPLAY=true` y `QUEUE_UNCERTAIN_PROMPT_RETRYABLE=true`. También se compiló el modelo real del commit anterior: ignora la fase opcional nueva y recupera `preparing` como cancelada. No se iniciaron agentes reales ni se automatizó la UI.

Revisión automática: 77 archivos de fuentes, tests, scripts y workflows sin coincidencias de patrones de secretos. La vía anterior de envío síncrono de cola se eliminó; queda un único call site de transporte en SessionStore, dentro de la continuación posterior a persistencia. Sin nuevas consultas a base de datos ni N+1. Los warnings preexistentes de concurrencia/deprecaciones y el aviso de recursos de SwiftTerm se conservan; el warning nuevo de captura del callback se corrigió antes de la verificación de commit.

Límites: esta política evita reintentos automáticos de una misma tarea tras una intención confirmada. Una caída entre guardar la intención y transmitir puede dejar un prompt sin enviar que requerirá revisión manual. Si no llegó a persistirse la intención y no hubo transmisión, el último archivo puede conservarlo como pendiente. No hay ACK del agente ni garantía de que un transporte aceptado se haya procesado exactamente una vez. La garantía se refiere a caídas de la app con el almacén local íntegro. Los tests simulan las ventanas de caída usando archivos reales y omitiendo pasos posteriores; no matan la app de uso personal. La verificación gráfica de los botones sigue siendo manual. Se conservan los límites de retención aprobados y los respaldos privados cuando una restauración necesite retirar tareas.

Evidencia: `/tmp/notchly-batch7-verification-commit.log`, `/tmp/notchly-batch7-audit.log`, `/tmp/notchly-batch7-compat.log`, `/tmp/notchly-batch7-security.json` y `/tmp/notchly-batch7-review.diff`.

## Octava tanda: preparación local y empaquetado compartido

`release.sh` prepara una release local de forma determinista: requiere versión numérica MAJOR.MINOR.PATCH (con prefijo v opcional), sección y enlace de comparación en CHANGELOG, y delega el build y empaquetado. Se eliminaron todas sus invocaciones Git/gh, el commit automático, push, pull/rebase, creación/borrado de tags y eliminación de releases. `--force` se rechaza. No hay prompts interactivos ni publicación desde las entradas locales.

`build-dmg.sh` requiere versión explícita y ejecuta primero `verify.sh`: tests Swift, tests Python, build Debug, fixture nativo y build Release. Después compila Release con los mismos parámetros de versión que CI y las versiones del lockfile; comprueba CFBundleShortVersionString y CFBundleVersion antes de firmar. El directorio de build puede indicarse como segundo argumento y se convierte en ruta absoluta. Los errores se muestran completos y detienen la ejecución.

CI y el builder local llaman a `package-dmg.sh`. El helper firma ad-hoc, verifica el bundle con `--deep --strict`, copia con ditto preservando la estructura del bundle y vuelve a verificar la copia. Crea y verifica el DMG en un staging privado junto al destino. Solo después reemplaza el archivo final mediante rename del mismo filesystem. La limpieza afecta únicamente al staging de esa ejecución. Los errores de firma, copia, creación o checksum abortan; el DMG anterior se conserva. La firma EdDSA y el appcast como artefacto siguen en el workflow de distribución.

Verificación: 252 tests Swift y 24 Python pasan, incluidos diez tests nuevos de scripts locales. Se inyectan errores en las doce etapas, desde el primer test hasta el checksum del DMG; cada fallo impide ejecutar etapas posteriores, conserva el artefacto anterior y limpia el staging. Los ejecutores simulados rechazan cualquier invocación Git/gh, prueban las dos entradas locales y ejecutan el paso real del YAML de CI con éxito y fallo de firma. Entradas con sustituciones de comandos, versiones malformadas, flags eliminados, rutas con espacios, changelog incompleto y metadatos inconsistentes quedan cubiertos. `bash -n`, Actionlint 1.7.12, fixture nativo y builds Debug/Release pasan sin nuevos warnings.

Se ejecutó `release.sh 0.33.1 /tmp/notchly-batch6-clean-build` con herramientas reales, usando una versión presente en el changelog para el fixture. Además del build de verificación se generó el bundle con esa versión explícita y un DMG de 5.276.778 bytes. La imagen se montó en modo de solo lectura sin abrir Finder ni lanzar la app: versión y build 0.33.1, firma estricta válida y symlink Applications correcto. Se desmontó al terminar. No se instalaron apps, usaron claves EdDSA reales ni publicaron releases.

La revisión automática examinó 79 archivos sin coincidencias de patrones de secretos ni nuevas consultas de datos/N+1. El empaquetador es un helper de las entradas verificadas y del job de release condicionado a verificación; conserva la firma ad-hoc existente. Developer ID, notarización, ciclo de actualización Sparkle con un feed de ensayo y ejecución hospedada/protección de ramas siguen pendientes. El README documenta el flujo local en inglés y español.

Evidencia: `/tmp/notchly-batch8-python.log`, `/tmp/notchly-batch8-local-tests.log`, `/tmp/notchly-batch8-release-real.log`, `/tmp/notchly-batch8-dmg-inspection.json`, `/tmp/notchly-batch8-actionlint.log`, `/tmp/notchly-batch8-security.json` y `/tmp/notchly-batch8-review.diff`.

## Resultados de verificación de la auditoría inicial

| Verificación | Resultado |
| --- | --- |
| Suite `NotchlyTests` | 131 tests, 0 fallos; ejecución de tests de 0.124 s, sin incluir compilación |
| Build Debug de la app | Bloqueado: Xcode 27.0 no tiene Metal Toolchain para compilar los shaders de SwiftTerm |
| Reproducciones aisladas | Ejecutadas con fuentes actuales y datos sintéticos en directorios temporales |
| Sintaxis de scripts | `bash -n` y parsing de Python correctos |
| Búsqueda automática de secretos | 58 archivos de fuentes, scripts y configuración; sin coincidencias de los patrones de claves privadas, tokens GitHub, claves AWS y claves OpenAI buscados |
| Rendimiento de la app en ejecución | No medido: Notchly no estaba ejecutándose y el build está bloqueado |

Los tests compilan lógica pura sin app host, SwiftTerm ni Sparkle. No validan la integración de PTY, acciones de SwiftUI, notificaciones, Metal o actualizaciones. La búsqueda de secretos por patrones no cubre todo formato posible ni el historial Git. No se ejecutaron comandos Git de escritura, publicaciones, restauraciones ni borrados de worktrees.

Reproducción: `python3 docs/audit_checks_2026_10_14.py`. El script compila fuentes en un directorio temporal, sustituye el directorio personal por un fixture para los almacenes de comandos e historial y reemplaza el ejecutable del runner por un productor sintético de salida. El código de la aplicación permanece intacto.

## Hallazgos de prioridad alta

### A01 Sparkle tiene vulnerabilidades conocidas

Ubicación: `Notchy.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`, versión 2.9.1; `Notchy/AppDelegate.swift:115`, inicio del updater.

La versión fijada está dentro de los rangos afectados de cinco avisos oficiales. Dos avisos de severidad alta afectan versiones hasta 2.9.5 y se corrigen en 2.9.6: [movimiento de archivos mediante ruta sin resolver](https://github.com/sparkle-project/Sparkle/security/advisories/GHSA-3x7w-j75x-ppq5) y [limpieza de caché mediante symlink cuando el updater corre como root](https://github.com/sparkle-project/Sparkle/security/advisories/GHSA-4v99-qgq9-6pxp). La explotación requiere condiciones locales y, según el aviso, ejecución privilegiada del instalador o updater; no se ha demostrado esa explotación en Notchly.

También afectan 2.9.1 los avisos de [traversal en actualizaciones delta](https://github.com/sparkle-project/Sparkle/security/advisories/GHSA-hg88-v3cw-3qrh), [corrección incompleta del traversal](https://github.com/sparkle-project/Sparkle/security/advisories/GHSA-gmj2-gq3j-vqmj) y [suplantación de metadatos por XPC](https://github.com/sparkle-project/Sparkle/security/advisories/GHSA-g3hp-f6mg-559v). Los dos problemas delta requieren una actualización firmada maliciosa, normalmente una clave EdDSA comprometida. El appcast actual distribuye DMG completos; no se observó una ruta delta activa. El aviso XPC afecta metadatos de la UI, no la integridad del código instalado.

Actualizar a una versión que contenga todas las correcciones. La versión estable anunciada al revisar es [Sparkle 2.10.0](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.0). Verificar el lockfile, el build y el ciclo real de actualización con un bundle de pruebas antes de distribuir.

### A02 La cola puede ejecutar prompts en un shell

Ubicación: `Notchy/SessionStore.swift:193` y `:202`; `Notchy/TerminalManager.swift:1577`; `Notchy/PanelContentView.swift:490`.

La cola se ofrece para cualquier sesión, incluida una terminal común. El único requisito para enviar es el estado agregado `.idle` o `.taskCompleted`. No confirma que un agente sea el proceso destinatario ni que haya terminado de arrancar. Después envía el texto como entrada cruda con Enter. En una terminal común, un prompt con sintaxis de shell se ejecuta como comando. Si el terminal todavía no existe, `sendCommand` devuelve sin hacer nada y la tarea ya quedó marcada `running`.

La prueba del modelo confirma que los prompts conservan ESC y saltos de línea. La prueba de envío crudo a un shell sintético imprime `AUDIT_PROMPT_REACHED_SHELL`. Estas pruebas verifican el modelo y el efecto en el shell; la carrera de montaje y arranque procede del flujo de código, sin prueba gráfica de extremo a extremo.

Vincular cada entrega a un panel y generación, verificar que el agente está listo, y cambiar a `running` únicamente cuando la entrega se confirme. Rechazar la cola en terminales comunes es el cambio de alcance mínimo. Si se desea arrancar un agente automáticamente desde la cola, requiere una decisión de producto. Conservar prompts multilínea mediante pegado protegido, neutralizando bytes de control.

### A03 Las sesiones exponen texto sensible a otros usuarios locales

Ubicación: `Notchy/SessionPersistence.swift:38`; `Notchy/TerminalSession.swift:202`.

La persistencia no impone permisos. Con umask `022`, la prueba crea el directorio con `0755` y `sessions.json` con `0644`. El archivo incluye comandos personalizados, prompts y el último resumen. Si los directorios antecesores permiten atravesar la ruta, otro usuario local puede leer esos datos. Los permisos de `history/` y `commands/` no protegen este archivo hermano.

Imponer `0700` en el almacén y `0600` en sesiones, temporales y backups, también al corregir archivos existentes. Mantener escritura atómica y comprobar permisos tras reescritura y recuperación de corrupción.

### A04 Los checkpoints usan el directorio padre del proyecto

Ubicación: `Notchy/SessionStore.swift:625`, `:672`, `:694` y `:717`; `Notchy/AppDelegate.swift:389`, `:407` y `:465`; `Notchy/SessionTabBar.swift:262` y `:477`.

`createSession(forDirectory:)` guarda el directorio del proyecto en `projectPath`. Las operaciones de checkpoints aplican después `deletingLastPathComponent`. Para `/repos/app`, operan desde `/repos`. Si el padre no es un repositorio, la funcionalidad falla. Si pertenece a otro repositorio, pueden guardar o restaurar archivos de ese repositorio. Dentro de un monorepo también cambia el alcance de restauración de `.`.

La transformación de ruta se comprobó con un fixture. No se ejecutó una restauración Git. Usar el directorio del proyecto y definir explícitamente si el snapshot cubre el proyecto o toda la raíz Git. Verificar los argumentos con un runner simulado y casos de repositorios anidados y proyectos en subdirectorios.

### A05 Descartar un worktree usa un directorio mutable

Ubicación: `Notchy/SessionStore.swift:822`; `Notchy/WorktreeManager.swift:105`; `Notchy/TerminalManager.swift:1457`.

Al descartar, la ruta enviada a `git worktree remove --force` es `s.workingDirectory`. Ese valor cambia al ejecutar `cd` y también mediante OSC 7 emitido por cualquier programa. Si pasa a apuntar a otro worktree registrado del mismo repo, el usuario puede confirmar el descarte de una pestaña y borrar el otro worktree con sus cambios. Si apunta a un subdirectorio, el descarte puede fallar y la sesión se cierra de todas formas.

El flujo se confirmó por lectura; no se borraron worktrees para probarlo. Usar una identidad estable del worktree, verificar que ruta, repo y rama corresponden al recurso creado por Notchly y detener la operación si hay error. La prueba debe simular cambios de cwd y OSC 7, comprobar el destino y garantizar que un fallo no cierre la sesión ni continúe con un borrado de rama.

### A06 Los ejecutores de Git pueden bloquearse indefinidamente

Ubicación: `Notchy/CheckpointManager.swift:71`; `Notchy/WorktreeManager.swift:50`.

Ambos ejecutores llaman a `waitUntilExit()` antes de drenar stdout y stderr. Si cualquiera de las tuberías se llena, el proceso espera a que se lea y el padre espera a que termine. Ninguno tiene timeout. En WorktreeManager además se lee stderr únicamente después de leer stdout, lo que también necesita drenaje concurrente.

La reproducción conserva el método de CheckpointManager y cambia únicamente ejecutable y argumentos por un proceso que produce 2 MiB. Se bloquea más de 3 segundos con stdout y con stderr, hasta que el supervisor mata el grupo de la prueba. El control que drena antes de esperar termina dentro del timeout y recoge los 2 MiB completos en ambos casos.

Drenar ambas salidas mientras el proceso corre, limitar bytes retenidos sin dejar de drenar, y añadir cancelación y timeout. Como existen dos implementaciones idénticas con el mismo defecto, un runner compartido pequeño evita corregir una y dejar la otra vulnerable al bloqueo. Comprobar salida simultánea, fallo, timeout y cancelación.

## Fiabilidad y rendimiento

### A07 La cola se atasca tras reinicios y tareas breves

Ubicación: `Notchy/TerminalSession.swift:33` y `:169`; `Notchy/SessionStore.swift:542` y `:578`.

La prueba guarda una tarea `running`, restaura la sesión y agrega otra: `startNext()` devuelve nil porque la primera sigue `running`, aunque su proceso terminó al salir de la app. Además, `finishRunning()` solo ocurre en una transición agregada a `.taskCompleted`; las tareas de menos de 7 segundos se excluyen de esa transición. Un cierre del agente o una interrupción tampoco recupera la tarea. La cola pertenece a la sesión, pero el envío usa el panel enfocado en ese instante: cambiar el foco puede dirigir la siguiente tarea a otro panel.

Separar el estado de ejecución de las notificaciones, conservar el panel destinatario y tratar restauración, cancelación y muerte del proceso como transiciones explícitas. Probar tareas breves, cambio de foco, varios paneles, cierre antes de entrega y reinicio con una tarea pendiente.

### A08 Los límites de almacenamiento no se cumplen en todos los caminos

Ubicación: `Notchy/SessionHistoryManager.swift:228`; `Notchy/CommandStore.swift:197`; `Notchy/AutocompleteRanker.swift:21`; `Notchy/TerminalSession.swift:33`.

La rotación del historial exige encontrar un salto de línea en los últimos 3 MiB. Con salida que nunca contiene `\n`, retorna sin rotar. El fixture conserva un archivo de 6,291,456 bytes, por encima del límite de 5 MiB. A medida que crece, cada nueva revisión de tamaño vuelve a leer el archivo completo en memoria.

La importación de comandos tampoco aplica el límite de 500. Con 500 comandos sintéticos de zsh, el almacén termina con 1,154 entradas al agregar los defaults. `loadCommands` tampoco limita los datos cargados. Cada carpeta replica el historial global, incluso comandos que pueden contener credenciales.

La cola retiene todas las tareas completadas y sus prompts, y los persiste juntos. `lowercasedCache` conserva cada comando distinto durante toda la ejecución, sin expulsión. Este crecimiento se establece por el código; no se midió consumo RSS de una sesión larga.

Rotar usando un máximo estricto aun sin delimitador, leyendo solo la cola necesaria; aplicar el límite tras carga e importación; acotar tareas finalizadas y caché. Para retención de prompts e importación de historial, confirmar la política de privacidad antes de cambiar lo visible al usuario. Medir 1,000 y 10,000 operaciones con datos sintéticos.

### A09 Persisten operaciones de disco y Git en el hilo de UI

Ubicación: `Notchy/AppDelegate.swift:380` y `:405`; `Notchy/SessionStore.swift:425` y `:822`; `Notchy/CommandPaletteView.swift:26`; `Notchy/CommandStore.swift:111`; `Notchy/ProjectConfig.swift:53`; `Notchy/TerminalManager.swift:1473`.

La construcción del menú ejecuta un `rev-parse` y un `for-each-ref` por sesión elegible: 2N procesos síncronos antes de mostrarlo. No es un N+1 de base de datos, pero tiene la misma amplificación por fila. Con diez sesiones son veinte ejecuciones, incluso si comparten repo. La creación y el descarte de worktrees también esperan a Git desde SessionStore, aislado al MainActor.

La paleta espera con `queue.sync` a una cola que también realiza escritura y carga de archivos: una caché caliente no garantiza que la cola esté libre. El prefetch reduce fallos de caché, pero no elimina esta espera. La configuración de confianza y la validación OSC 7 hacen consultas de disco en main, lo que puede bloquear con volúmenes lentos.

Preparar snapshots asíncronos para el menú, agrupar por repo, ejecutar operaciones Git fuera de main y usar entrega asíncrona para comandos. Medir número de procesos y tiempo de respuesta con 1, 10 y 50 sesiones, repositorios compartidos y almacenamiento lento. No hay base de datos ni ORM propios en esta app; no se introdujo ningún acceso a datos nuevo en la aplicación durante la auditoría.

### A10 El debounce puede impedir detectar actividad continua

Ubicación: `Notchy/TerminalManager.swift:429`.

Cada chunk mueve el timer a 150 ms en el futuro. Si llegan datos con intervalos menores de 150 ms, la clasificación puede quedar aplazada todo el tiempo. Esto retrasa estados, prevención del sleep y avance de la cola. No es cierto que la evaluación esté garantizada cada 150 ms.

Usar evaluación coalescida con espera máxima y comprobación final al quedar quieto. Probar con reloj controlado que un flujo continuo durante varios segundos produce evaluaciones acotadas, sin una evaluación por chunk.

### A11 Una versión futura del archivo de sesiones se puede perder

Ubicación: `Notchy/SessionPersistence.swift:85`; `Notchy/SessionStore.swift:238` y `:273`.

Una versión desconocida retorna nil sin conservar backup. La prueba con `version = 999` devuelve nil y cero backups. SessionStore interpreta esa respuesta como ausencia de sesiones, puede crear una terminal nueva y guardar sobre el archivo. Un downgrade puede perder el estado de una versión más reciente.

Distinguir archivo ausente, corrupto e incompatible. Preservar el archivo incompatible y evitar sobrescribirlo hasta decidir cómo recuperar. Verificar que abrir y cerrar una versión antigua deja los bytes intactos.

### A12 La previsualización no limita el tipo de archivo ni las cargas obsoletas

Ubicación: `Notchy/FilePreviewView.swift:113`; `Notchy/TerminalManager.swift:1016`.

La ruta solo necesita existir. El tamaño puede ser cero o desconocido, y `Data(contentsOf:)` no exige archivo regular: una FIFO o un dispositivo puede bloquear o producir datos sin límite. El trabajo detached continúa al cerrar o cambiar el preview; su resultado puede abrir externamente un archivo cuyo preview ya fue cancelado. Un archivo comprimido de imagen pequeño tampoco garantiza una imagen decodificada pequeña.

Aceptar archivos regulares, limitar lectura por descriptor y dimensiones de imágenes, y comprobar cancelación e identidad de solicitud antes de publicar el resultado o abrir una aplicación externa. Probar FIFO, archivo grande, cambio rápido de solicitud y cierre durante lectura.

### A13 Actualizar una versión anterior elimina versiones nuevas del appcast

Ubicación: `scripts/update-appcast.py:67`.

La regex de sustitución puede empezar en un `<item>` anterior y atravesar varios hasta encontrar la versión buscada. El fixture empieza con versiones 3.0.0, 2.0.0 y 1.0.0. Al actualizar 2.0.0 con el script real copiado al entorno temporal, quedan únicamente 2.0.0 y 1.0.0. Se pierde 3.0.0 y la actualización más nueva deja de anunciarse.

Manipular los nodos XML por versión o limitar el match a un solo item. Verificar actualización de primera, intermedia y última versión, idempotencia y atributos XML correctamente escapados.

## Superficies que requieren decisiones de seguridad

### Entrada de portapapeles y enlaces

`TerminalManager.swift:1080` sanea el pegado del menú contextual, pero no sobrescribe `paste(_:)`. Cmd+V hereda el método de SwiftTerm 1.12.0 en `MacTerminalView.swift:1861`, que envía contenido sin ese saneamiento. El menú contextual, por su parte, envía el texto directamente y omite bracketed paste; puede ejecutar líneas que Cmd+V habría protegido como un único pegado. Unificar ambas rutas preservando el pegado protegido es una corrección concreta.

La auditoría inicial relacionó el parser OSC 52 de `Terminal.swift` con el callback de portapapeles de `MacLocalTerminalView.swift`. El fixture de la quinta tanda corrigió esa conclusión: SwiftTerm 1.12.0 para macOS no reenviaba el callback del núcleo al delegado de vista, por lo que no se demostró una escritura efectiva en el portapapeles de esta app. La quinta tanda establece explícitamente el bloqueo decidido por el usuario, interceptando OSC 52 antes del decoder y rechazando también el callback de vista. La copia manual sigue disponible. No se leyó ni modificó el portapapeles del sistema en el fixture.

El método `requestOpenLink` de TerminalManager no era un callback de `LocalProcessTerminalViewDelegate`, por lo que no controlaba el delegado real de enlaces de SwiftTerm. Ese delegado usaba la apertura por defecto de la librería. El método preexistente del manager se conserva como wrapper del adaptador protegido, sin apertura independiente. La quinta tanda instala un adaptador en `terminalDelegate`, valida http/https/mailto y exige gesto explícito sobre el terminal vivo. Los esquemas de aplicaciones, file, datos y scripts se rechazan en enlaces. Las acciones explícitas sobre rutas locales usan URL de archivo local, sin autoridades remotas.

### Confianza y permisos del sistema

La línea base conservaba la confianza de `.notchy.json` por ruta, cubriendo también cambios posteriores del archivo. La quinta tanda vincula aprobación y rechazo a ruta canónica y SHA-256 de los bytes inspeccionados. Un contenido diferente vuelve a pedir aprobación en la siguiente creación/reinicio del terminal; las decisiones legacy sin huella no autorizan contenido automáticamente. La confianza del JSON no verifica archivos o scripts a los que ese comando haga referencia.

La app no está sandboxed y solicita Full Disk Access. Su función de terminal justifica ejecutar comandos del usuario, pero FDA amplía también el alcance de esos procesos. Mantener el permiso opcional y revisar si basta acceso selectivo para los flujos que lo usan. No se verificó un bypass de TCC.

### Distribución y CI

La firma sigue siendo ad-hoc y el bundle no se notariza. La sexta tanda elimina la supresión de errores de firma y exige verificación estricta antes de publicar. La firma EdDSA de Sparkle y HTTPS ya están configurados: no falta toda protección de actualizaciones. Developer ID y notarización requieren identidad y configuración de distribución. [Documentación oficial de Sparkle](https://sparkle-project.org/documentation/).

La sexta tanda comparte tests Swift/Python, builds Debug/Release y fixture nativo entre PR/main y tags. La release depende de ese workflow y falla si falla cualquier verificación. Actions por SHA, permisos por job, clave temporal con trap y appcast manual están implementados. La ejecución hospedada y la protección de ramas quedan por comprobar tras subir los cambios.

## Controles ya presentes

- Gate de confianza para `.notchy.json`, bloqueo de variables de carga y archivos de inicio, y validación de ubicación del shell.
- Escapado de rutas para el shell y saneamiento de nombres y resúmenes visibles.
- Aislamiento del índice temporal de checkpoints con permisos `0700` y argumentos Git separados del shell.
- Historial y comandos con directorios `0700`, archivos `0600`, escritura agrupada y caché de directorios limitada.
- Persistencia atómica, tareas de confirmación cancelables y políticas testeadas de repaint y GPU.
- Repaint forzado restringido al panel visible y no key; el MTKView de SwiftTerm está pausado y dibuja por invalidación, por lo que no se confirmó un bucle Metal continuo en reposo.

No se encontraron endpoints HTTP propios, SQL, renderizado de HTML de usuario ni claves privadas incrustadas en las fuentes examinadas. Las recomendaciones web de CSRF, CORS y paginación SQL no son aplicables al núcleo nativo. Los agentes externos, comandos ejecutados por el usuario y servicios de esos agentes quedan fuera del código propio de Notchly.

## Plan de correcciones para confirmar

1. Restablecer la verificación completa instalando el componente Metal de Xcode; ejecutar build y suite. No cambiar preferencias del usuario ni su shell para compensar el fallo.
2. Corregir permisos de sesiones, selección de directorio de checkpoints, identidad de worktrees, drenaje y timeout de procesos, conservación de versiones desconocidas y actualización del appcast. Actualizar Sparkle a una versión corregida. Cubrir cada defecto con una prueba que reproduzca el comportamiento actual.
3. Corregir la entrega y recuperación de la cola. Confirmar primero si la cola rechaza terminales comunes o arranca un agente; fijar el panel destinatario y la política de tareas interrumpidas. Mantener notificaciones independientes de la ejecución.
4. Hacer efectivos los límites de historial y comandos, acotar cachés y sacar los accesos bloqueantes de main. Confirmar la retención visible de tareas y la importación del historial antes de modificar su comportamiento.
5. Unificar pegado y resolver previews cancelados. Acordar políticas de OSC 52, esquemas URL y renovación de confianza. Mejorar CI y distribución según la identidad de firma disponible.

Aceptar cada tanda únicamente con build de app, tests relevantes y regresión de las sesiones existentes. Para rendimiento, comparar antes y después apertura de terminal, respuesta del menú y paleta, CPU con panel oculto y visible, y memoria/disco después de cargas sostenidas. Las reproducciones actuales demuestran defectos; no son un benchmark de una versión corregida.

## Evidencia de las reproducciones

```text
SESSION_DIRECTORY_MODE=755
SESSION_FILE_MODE=644
QUEUE_STUCK_AFTER_RESTORE=true
FUTURE_VERSION_RETURNS_NIL=true; BACKUPS=0
QUEUED_PROMPT_RETAINS_ESC=true; RETAINS_NEWLINE=true
PROJECT_PARENT=/tmp/fixture
SEEDED_COMMANDS=1154; DECLARED_CAP=500
NO_NEWLINE_LOG_BYTES=6291456; DECLARED_CAP=5242880
WAIT_BEFORE_DRAIN_STDOUT=blocked_after_3s
WAIT_BEFORE_DRAIN_STDERR=blocked_after_3s
DRAIN_CONTROL_STDOUT=DRAINED_BYTES=2097152
DRAIN_CONTROL_STDERR=DRAINED_BYTES=2097152
RAW_PROMPT_AT_SHELL=AUDIT_PROMPT_REACHED_SHELL
APPCAST_VERSIONS_AFTER_UPDATING_2=["2.0.0", "1.0.0"]
```

Limitaciones: no hubo build completo, pruebas gráficas de extremo a extremo, fuzzing del parser del terminal, evaluación del instalador privilegiado ni mediciones en Instruments. La cobertura global del código propio no equivale a certificación de seguridad de la app y sus agentes externos.
