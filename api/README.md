# API · El Portal de Cafayate

Cloudflare Worker `portal-api` publicado en https://api.elportaldecafayate.com.ar.
Se despliega solo (Workers Builds) en cada push a `main`, con el `wrangler.jsonc` de la raíz del repo (el build usa la raíz `/`). En las demás ramas, Workers Builds arma una vista previa con `npx wrangler preview`.

- Datos y usuarios: Neon Postgres (funciones `auth_*` y `api_datos`).
- Secrets (Cloudflare > portal-api > Settings > Variables and secrets, tipo Secret; nunca en el repo):
  - `DATABASE_URL`: conexión a Neon.
  - `SMTP_USER` / `SMTP_PASS`: cuenta de Google Workspace del estudio y su contraseña de aplicación, para los mails con códigos. Sin ellos no se mandan mails ni se exige registrar el mail.
  - `ANTHROPIC_API_KEY` (opcional): activa `/api/chat`.

| Ruta | Método | Sesión |
|---|---|---|
| /api/status | GET | no |
| /api/auth/login | POST | no |
| /api/auth/cambiar-pass | POST | sí |
| /api/auth/recuperar | POST | no |
| /api/auth/recuperar/confirmar | POST | no |
| /api/auth/mail/registrar | POST | sí |
| /api/auth/mail/confirmar | POST | sí |
| /api/auth/logout | POST | sí |
| /api/me | GET | sí |
| /api/data | GET | sí (reportes) |
| /api/chat | POST | sí (reportes) |
