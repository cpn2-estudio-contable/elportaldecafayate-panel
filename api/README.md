# API · El Portal de Cafayate

Cloudflare Worker `portal-api`, publicado en https://api.elportaldecafayate.com.ar.
Workers Builds lo despliega solo en cada push a `main`, usando `wrangler.jsonc` de la raíz del repo (`main: api/worker.js`).

- Datos y usuarios: Neon Postgres. La API solo llama funciones (`auth_*`, `api_datos`); la lógica vive en la base (ver `db/`).
- La web (login y tablero) está en otro repo: `cpn2-estudio-contable/elportaldecafayate` (GitHub Pages).
- CORS: `https://elportaldecafayate.com.ar`, `https://www.elportaldecafayate.com.ar`, `http://localhost:8080`, `http://127.0.0.1:8080`.

## Secretos y variables

Se cargan en Cloudflare → `portal-api` → Settings → Variables and Secrets, **siempre de tipo Secret** (un deploy puede borrar los de tipo Text). Nunca en el repo.

| Nombre | Tipo | Para qué |
|---|---|---|
| `DATABASE_URL` | Secret, obligatorio | Cadena de conexión de Neon (rol `portal_api`) |
| `SMTP_USER` | Secret | Cuenta que envía los mails (admin@cpn2estudiocontable.com.ar) |
| `SMTP_PASS` | Secret | Contraseña de aplicación de Google de esa cuenta |
| `SMTP_HOST` | opcional | Por defecto `smtp.gmail.com` (puerto 465) |
| `ANTHROPIC_API_KEY` | Secret, opcional | Activa el chat con IA; sin ella el tablero responde con reglas locales |
| `MODELO` | opcional | Modelo del chat; por defecto `claude-sonnet-5-5` |

Sin `SMTP_USER` y `SMTP_PASS` no se envían mails y **no se exige** verificar el mail (para que nadie quede bloqueado).

## Rutas

Sesión: `Authorization: Bearer <token>` (64 hex, 8 h). Con sesión, la API responde 401 si venció, 403 `{cambiar:true}` si debe cambiar la contraseña y 403 `{verificar_mail:true}` si debe verificar el mail (solo con SMTP configurado).

| Ruta | Método | Sesión | Cuerpo / respuesta |
|---|---|---|---|
| /api/status | GET | no | `{ok, ia, mail}` |
| /api/auth/login | POST | no | `{dni, password}` → `{ok, token, debe_cambiar_pass, debe_verificar_mail, usuario}` |
| /api/auth/cambiar-pass | POST | sí | `{actual, nueva}` |
| /api/auth/recuperar | POST | no | `{dni}` → `{ok, email_mascara?, enviado?}` (no revela si el DNI existe) |
| /api/auth/recuperar/confirmar | POST | no | `{dni, codigo, nueva}` |
| /api/auth/mail/registrar | POST | sí | `{email}` → `{ok, email}`; manda un código de 6 dígitos (nunca vuelve al navegador) |
| /api/auth/mail/confirmar | POST | sí | `{codigo}` → `{ok, email_mascara}` |
| /api/auth/logout | POST | sí | `{ok}` |
| /api/me | GET | sí | `{ok, usuario}` |
| /api/data?anio&mes | GET | sí (reportes) | Datos del tablero; por defecto 2026 / 9 |
| /api/chat | POST | sí (reportes) | `{q}` → `{a}`; 404 si no hay `ANTHROPIC_API_KEY` |
