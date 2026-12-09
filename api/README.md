# API · El Portal de Cafayate

Cloudflare Worker `portal-api` publicado en https://api.elportaldecafayate.com.ar.
Se despliega solo (Workers Builds) cada vez que cambia esta carpeta en `main`.

- Datos y usuarios: Neon Postgres (funciones `auth_*` y `api_datos`).
- Secrets `DATABASE_URL`, `ANTHROPIC_API_KEY`, `SMTP_USER`, `SMTP_PASS`: se cargan en Cloudflare (Settings > Variables and secrets, tipo Secret). Nunca en el repo.
- IA: `ia.js` usa el SDK oficial `@anthropic-ai/sdk` con el modelo fijo `CLAUDE_MODEL` y `CLAUDE_MAX_TOKENS` (sólo se cambian editando esas constantes). Límite: 10 pedidos/min por usuario y por IP (binding `IA_LIMITER`).

| Ruta | Método | Sesión |
|---|---|---|
| /api/status | GET | no |
| /api/auth/login | POST | no |
| /api/auth/cambiar-pass | POST | sí |
| /api/auth/recuperar | POST | no |
| /api/auth/recuperar/confirmar | POST | no |
| /api/auth/logout | POST | sí |
| /api/me | GET | sí |
| /api/data | GET | sí (reportes) |
| /api/chat | POST | sí (reportes) — asistente del tablero: `{ q, historial?, anio?, mes? }` |
| /api/ia/analizar | POST | sí (reportes) — body: `{ instruccion, texto }` o `{ instruccion, datos }` |
| /api/ayuda | POST | sí — Ayuda del estudio: `{ consulta, origen: ia/manual, pregunta_ia?, vista?, email? }`. Sale desde SMTP_USER a los auditores con mail confirmado, con Reply-To del usuario |

## Módulo de carga de datos, parámetros y usuarios

Cada ruta llama a una función de la base `fn(token, datos jsonb)` que controla el permiso (ver `db/05_carga.sql`).
Operario: carga y ve lo suyo. Auditor: además revisa, define parámetros y gestiona usuarios.

| Ruta | Método | Quién | Para qué |
|---|---|---|---|
| /api/carga/inicio | GET | carga | Conceptos, cajas y reglas para el formulario (`?todos=true`: incluye desactivados, auditor) |
| /api/carga | POST | carga | Nueva carga `{concepto_id, fuente_id, fecha, importe, medio_pago, turno, comprobante, observacion, periodo}` |
| /api/carga/lista | GET | carga | `?desde&hasta&estado&origen&fuente_id&concepto_id&usuario_id` (operario: solo lo suyo) |
| /api/carga/anular | POST | carga | `{id, motivo}` (operario: lo suyo, dentro del plazo o si fue observado) |
| /api/carga/resumen | GET | carga | `?anio&mes`: pendientes del mes; al auditor le suma el análisis (fijo/variable, naturaleza, centro, concepto) |
| /api/carga/revisar | POST | auditor | `{ids, estado: aprobado/observado/pendiente, nota}` |
| /api/param/concepto | POST | auditor | Alta/edición de un concepto y sus parámetros |
| /api/param/fuente | POST | auditor | Alta/edición de una caja o cuenta |
| /api/param/general | POST | auditor | `{dias_retroactivos, horas_edicion, revision, medios_pago, turnos}` |
| /api/usuarios | GET | auditor | Lista de usuarios y roles |
| /api/usuarios | POST | auditor | `{dni, nombre, rol}`: alta con contraseña inicial 12345 (cambio obligatorio) |
| /api/usuarios/actualizar | POST | auditor | `{id, accion: blanquear/activar/desactivar/rol/nombre, rol?, nombre?}` |


## Asistente IA del tablero
- Servidor: `api/ia.js` (modelo fijo `claude-haiku-5-5`) + `api/panel-contexto.js` (arma los datos de los paneles e indicadores ya calculados).
- Frontend: `web/asistente.js`, se agrega a `panel.html` con `<script src="asistente.js" charset="utf-8" defer></script>`.
