# Verificación de la integración de Kestro en Notchly

Fecha: 2026-12-05. Código verificado: `4f3e524730bfb46783830bb23cff3a568f746501`.
Base de comparación: Notchly `929d657`; fuente Kestro `8c1aaca`.

## Resultado

Las capacidades seleccionadas se integraron en Swift y las interfaces existentes, sin importar Tauri, React, xterm.js ni el runtime de Kestro. Se verificaron siete proveedores (Claude Code, Codex, OpenCode, Hermes, Gemini CLI, Kiro y Grok Build), identidad real del proceso, revisión de solicitudes, recuperación de conversaciones, cola persistente para Claude/OpenCode, centro de atención, métricas locales, productividad, revisión Git e inventario de recursos. No se introduce un IDE ni una segunda cola.

## Verificación automatizada y nativa

- Local: 376 tests Swift sin fallos y 37 tests Python sin fallos; builds Debug y Release; fixtures de protección del terminal, PTY y ayuda de permisos EN/ES. `scripts/verify.sh` terminó con código 0.
- CI hospedado: [Verification #5](https://github.com/javierpr0/Notchly/actions/runs/47570834827), commit exacto `4f3e524`, Xcode 26.3, job verify exitoso. Total 376 tests Swift (uno omitido por disponibilidad del modelo), 37 Python, builds Debug y Release y fixtures nativos correctos.
- QA aislada: siete procesos de prueba simultáneos, cambios de estado, colas completadas en Claude y OpenCode, navegación exacta de panes, confirmación/cancelación de cierre y dormancia, despertar, restauración de diez sesiones, splits, selección visible de pestañas desbordadas, reanudación explícita por ID sin duplicación, preview de texto, inserción de dictado y pegado mediante portapapeles nombrado.
- No se utilizaron conversaciones personales, cuentas autenticadas, portapapeles general ni micrófono. Las pruebas con adaptadores son fixtures y no certifican sesiones autenticadas de los siete proveedores.

## Rendimiento

Mismo fixture nativo aislado, muestras de dos segundos y proceso de aplicación medido, no hijos PTY.

| Métrica | Base | Integrada |
|---|---:|---:|
| Apertura fría | 220.8 ms | 164.7 ms |
| Reapertura caliente | 5.8 ms | 5.1 ms |
| Cambio de cinco pestañas | 71.8 ms | 67.1 ms |
| CPU oculta en reposo (5 PTY) | 0.38% | 0.37% |
| CPU streaming oculta (5 PTY) | 8.08% | 8.35% |
| CPU streaming visible (5 PTY) | 9.45% | 9.39% |

Se corrigió la regresión inicial del streaming evitando escanear y actualizar estado para comandos ordinarios sin agente. No se relaja la identidad del proceso en uso sensible. Se comprobó visualmente la salida recibida con el panel oculto al reabrirlo sin clic adicional. La lectura de sesiones/progreso/consumo en SQLite mantiene constante el número de consultas al pasar de 1 a 101 filas en fixtures; los listados operan sobre caché en memoria limitada.

## Dictado local

Backend SpeechAnalyzer/AssetInventory; instalación y micrófono por acción explícita. Capturas sintéticas en español e inglés, RAM acotada, procesamiento local y preservación de los activos originales. La descarga de inglés (EE. UU.) quedó comprobada con autorización del usuario: 8.666 s, delta aproximado de 221,802,496 bytes y transcripción del fixture inglés en 0.268 s. Véase [Dictado local](dictation-local.md) para métricas y limitaciones.

## Candidato firmado

- Fuente: `4f3e524`; ruta local: `build-release/signed-integrated-20261205/Notchly.dmg`.
- Developer ID Application: Ticketero LLC (9Y4W6PM474), hardened runtime y timestamp; arm64/x86_64. Entitlement de entrada de audio conservado.
- Apple notarizó app (`1a4114c5-9abf-464d-a9f9-c588cfaaf377`) y DMG (`e0f3d68c-9a4c-4180-a982-c96f92566a86`), ambos Accepted. Stapler y Gatekeeper aprobados, incluida app montada del DMG.
- SHA256 DMG: `bb61a0f369a048b3df3c6775616aff88b46f384ed346c80b408f76e9faaddd93`.
- Es un candidato local, no una release publicada. El workflow de distribución exige secretos válidos del propietario y no acepta firma ad-hoc. Véase [Distribución](distribution.md).

Las comprobaciones de seguridad y persistencia del alcance pasaron. Se mantuvieron las exclusiones deliberadas: automatizaciones autónomas, servidor MCP de control, acceso remoto, IDE completo y despliegue. Se conservaron los planes y cambios ajenos a esta integración.
