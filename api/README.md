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

## Asistente IA del tablero
- Servidor: `api/ia.js` (modelo fijo `claude-haiku-5-5`) + `api/panel-contexto.js` (arma los datos de los paneles e indicadores ya calculados).
- Frontend: `web/asistente.js`, se agrega a `panel.html` con `<script src="asistente.js" charset="utf-8" defer></script>`.
