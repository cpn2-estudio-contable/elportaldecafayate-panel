-- CPN² · El Portal de Cafayate · tablas de acceso (usuarios, sesiones, auditoría)
-- Copia de lo que está en Neon (proyecto plain-rain-66895632, base portal). SIN usuarios ni datos personales:
-- los usuarios se dan de alta con usuario_alta() directamente en la base (ver db/README.md).
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE roles (
  codigo text PRIMARY KEY,                       -- operario / administrador / auditor
  nombre text NOT NULL,
  puede_cargar boolean NOT NULL,
  puede_ver_reportes boolean NOT NULL,
  puede_ver_auditoria boolean NOT NULL,
  puede_gestionar_usuarios boolean NOT NULL
);
INSERT INTO roles VALUES
  ('operario',      'Operario',      true,  false, false, false),
  ('administrador', 'Administrador', false, true,  false, false),
  ('auditor',       'Auditor',       true,  true,  true,  true);

CREATE TABLE usuarios (
  id serial PRIMARY KEY,
  dni text NOT NULL UNIQUE CHECK (dni ~ '^[0-9]{7,8}$'),
  nombre text NOT NULL,
  email text,                                    -- solo queda cargado al confirmar el código
  rol text NOT NULL REFERENCES roles(codigo),
  pass_hash text NOT NULL,                       -- bcrypt (pgcrypto)
  debe_cambiar_pass boolean NOT NULL DEFAULT true,
  activo boolean NOT NULL DEFAULT true,
  intentos_fallidos int NOT NULL DEFAULT 0,
  bloqueado_hasta timestamptz,
  ultimo_login timestamptz,
  creado_en timestamptz NOT NULL DEFAULT now(),
  email_verificado boolean NOT NULL DEFAULT false,
  email_verificado_en timestamptz
);

CREATE TABLE sesiones (
  token_hash text PRIMARY KEY,                   -- sha256 del token; el token en sí nunca se guarda
  usuario_id int NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
  creada_en timestamptz NOT NULL DEFAULT now(),
  expira_en timestamptz NOT NULL,
  ip text,
  agente text
);

CREATE TABLE recuperaciones (                    -- códigos para recuperar la contraseña (vencen en 15 min)
  id bigserial PRIMARY KEY,
  usuario_id int NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
  codigo_hash text NOT NULL,
  expira_en timestamptz NOT NULL,
  usado boolean NOT NULL DEFAULT false,
  intentos int NOT NULL DEFAULT 0,
  creado_en timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE verificaciones_mail (               -- códigos para confirmar el mail (vencen en 30 min)
  id bigserial PRIMARY KEY,
  usuario_id int NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
  email text NOT NULL,
  codigo_hash text NOT NULL,
  creado_en timestamptz NOT NULL DEFAULT now(),
  expira_en timestamptz NOT NULL,
  intentos int NOT NULL DEFAULT 0,
  usado boolean NOT NULL DEFAULT false
);

CREATE TABLE auditoria (
  id bigserial PRIMARY KEY,
  fecha timestamptz NOT NULL DEFAULT now(),
  usuario_id int REFERENCES usuarios(id),
  accion text NOT NULL,                          -- login_ok, login_error, cambio_pass, mail_verificado, ...
  detalle jsonb
);
CREATE INDEX auditoria_fecha_idx ON auditoria (fecha DESC);
