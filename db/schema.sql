-- CPN² · El Portal de Cafayate · estructura completa de la base (Neon, proyecto "elportaldecafayate")
-- Generado desde la base real el 2026-12-09. Sirve para recrear la base desde cero (sin datos, salvo los roles).
-- Los cambios posteriores van en db/migraciones/ y después se actualiza este archivo.

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- =========================== tablas ===========================

-- ---- datos financieros ----
CREATE TABLE fuentes (                    -- Caja Base Emi, Caja Base Refishop, Extracto Bancario...
  id serial,
  nombre text NOT NULL,
  CONSTRAINT fuentes_nombre_key UNIQUE (nombre),
  CONSTRAINT fuentes_pkey PRIMARY KEY (id)
);

CREATE TABLE movimientos (
  id bigserial,
  fecha date NOT NULL,
  concepto text NOT NULL,
  importe numeric(16,2) NOT NULL,         -- negativo = egreso
  imputacion text,
  categoria text,
  fuente_id integer,
  creado_en timestamp with time zone NOT NULL DEFAULT now(),
  cargado_por integer,
  CONSTRAINT movimientos_pkey PRIMARY KEY (id)
);

CREATE TABLE cashflow_semanal (
  periodo date NOT NULL,                  -- primer día del mes
  orden integer NOT NULL,
  concepto text NOT NULL,
  origen text,                            -- Portal / Bancario / ...
  total numeric(16,2),
  semanas numeric(16,2)[] NOT NULL,       -- importes por semana
  CONSTRAINT cashflow_semanal_pkey PRIMARY KEY (periodo, orden)
);

CREATE TABLE conceptos_mensuales (
  anio integer NOT NULL,
  mes integer NOT NULL,
  concepto text NOT NULL,
  importe numeric(16,2) NOT NULL,
  CONSTRAINT conceptos_mensuales_pkey PRIMARY KEY (anio, mes, concepto),
  CONSTRAINT conceptos_mensuales_mes_check CHECK (((mes >= 1) AND (mes <= 12)))
);

CREATE TABLE presupuesto (
  anio integer NOT NULL,
  mes integer NOT NULL,
  tipo text NOT NULL,
  importe numeric(16,2) NOT NULL,
  CONSTRAINT presupuesto_pkey PRIMARY KEY (anio, mes, tipo),
  CONSTRAINT presupuesto_mes_check CHECK (((mes >= 1) AND (mes <= 12))),
  CONSTRAINT presupuesto_tipo_check CHECK ((tipo = ANY (ARRAY['INGRESOS'::text, 'EGRESOS'::text])))
);

CREATE TABLE cobertura_fuentes (          -- serie "src" del tablero
  anio integer NOT NULL,
  mes integer NOT NULL,
  fuente text NOT NULL,
  valor numeric(10,2) NOT NULL,
  CONSTRAINT cobertura_fuentes_pkey PRIMARY KEY (anio, mes, fuente)
);

-- ---- usuarios y seguridad ----
CREATE TABLE roles (
  codigo text NOT NULL,
  nombre text NOT NULL,
  puede_cargar boolean NOT NULL,
  puede_ver_reportes boolean NOT NULL,
  puede_ver_auditoria boolean NOT NULL,
  puede_gestionar_usuarios boolean NOT NULL,
  CONSTRAINT roles_pkey PRIMARY KEY (codigo)
);

CREATE TABLE usuarios (
  id serial,
  dni text NOT NULL,
  nombre text NOT NULL,
  email text,
  rol text NOT NULL,
  pass_hash text NOT NULL,
  debe_cambiar_pass boolean NOT NULL DEFAULT true,
  activo boolean NOT NULL DEFAULT true,
  intentos_fallidos integer NOT NULL DEFAULT 0,
  bloqueado_hasta timestamp with time zone,
  ultimo_login timestamp with time zone,
  creado_en timestamp with time zone NOT NULL DEFAULT now(),
  email_verificado boolean NOT NULL DEFAULT false,
  email_verificado_en timestamp with time zone,
  CONSTRAINT usuarios_dni_key UNIQUE (dni),
  CONSTRAINT usuarios_pkey PRIMARY KEY (id),
  CONSTRAINT usuarios_dni_check CHECK ((dni ~ '^[0-9]{7,8}$'::text))
);

CREATE TABLE sesiones (
  token_hash text NOT NULL,               -- sha256 del token; el token nunca se guarda
  usuario_id integer NOT NULL,
  creada_en timestamp with time zone NOT NULL DEFAULT now(),
  expira_en timestamp with time zone NOT NULL,
  ip text,
  agente text,
  CONSTRAINT sesiones_pkey PRIMARY KEY (token_hash)
);

CREATE TABLE recuperaciones (
  id bigserial,
  usuario_id integer NOT NULL,
  codigo_hash text NOT NULL,
  expira_en timestamp with time zone NOT NULL,
  usado boolean NOT NULL DEFAULT false,
  intentos integer NOT NULL DEFAULT 0,
  creado_en timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT recuperaciones_pkey PRIMARY KEY (id)
);

CREATE TABLE verificaciones_mail (
  id bigserial,
  usuario_id integer NOT NULL,
  email text NOT NULL,
  codigo_hash text NOT NULL,
  creado_en timestamp with time zone NOT NULL DEFAULT now(),
  expira_en timestamp with time zone NOT NULL,
  intentos integer NOT NULL DEFAULT 0,
  usado boolean NOT NULL DEFAULT false,
  CONSTRAINT verificaciones_mail_pkey PRIMARY KEY (id)
);

CREATE TABLE auditoria (
  id bigserial,
  fecha timestamp with time zone NOT NULL DEFAULT now(),
  usuario_id integer,
  accion text NOT NULL,
  detalle jsonb,
  CONSTRAINT auditoria_pkey PRIMARY KEY (id)
);

-- ---- claves foráneas e índices ----
ALTER TABLE auditoria ADD CONSTRAINT auditoria_usuario_id_fkey FOREIGN KEY (usuario_id) REFERENCES usuarios(id);
ALTER TABLE movimientos ADD CONSTRAINT movimientos_cargado_por_fkey FOREIGN KEY (cargado_por) REFERENCES usuarios(id);
ALTER TABLE movimientos ADD CONSTRAINT movimientos_fuente_id_fkey FOREIGN KEY (fuente_id) REFERENCES fuentes(id);
ALTER TABLE recuperaciones ADD CONSTRAINT recuperaciones_usuario_id_fkey FOREIGN KEY (usuario_id) REFERENCES usuarios(id) ON DELETE CASCADE;
ALTER TABLE sesiones ADD CONSTRAINT sesiones_usuario_id_fkey FOREIGN KEY (usuario_id) REFERENCES usuarios(id) ON DELETE CASCADE;
ALTER TABLE usuarios ADD CONSTRAINT usuarios_rol_fkey FOREIGN KEY (rol) REFERENCES roles(codigo);
ALTER TABLE verificaciones_mail ADD CONSTRAINT verificaciones_mail_usuario_id_fkey FOREIGN KEY (usuario_id) REFERENCES usuarios(id) ON DELETE CASCADE;

CREATE INDEX movimientos_fecha_idx ON public.movimientos USING btree (fecha);
CREATE INDEX movimientos_categoria_idx ON public.movimientos USING btree (categoria);
CREATE INDEX auditoria_fecha_idx ON public.auditoria USING btree (fecha DESC);

-- ---- roles (datos base) ----
INSERT INTO roles VALUES ('administrador', 'Administrador', false, true, false, false);
INSERT INTO roles VALUES ('auditor', 'Auditor', true, true, true, true);
INSERT INTO roles VALUES ('operario', 'Operario', true, false, false, false);

-- =========================== funciones ===========================

CREATE OR REPLACE FUNCTION public.codigo_6()
 RETURNS text
 LANGUAGE sql
 SET search_path TO 'public'
AS $function$
  SELECT lpad(((('x' || encode(gen_random_bytes(4), 'hex'))::bit(32)::bigint % 1000000))::text, 6, '0');
$function$
;

CREATE OR REPLACE FUNCTION public.mail_mascara(p_email text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  SELECT CASE WHEN p_email IS NULL THEN NULL
    ELSE left(split_part(p_email,'@',1), 2) || '***@' || split_part(p_email,'@',2) END;
$function$
;

CREATE OR REPLACE FUNCTION public.mail_valido(p text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
AS $function$
  SELECT p ~* '^[a-z0-9._%+\-]+@[a-z0-9\-]+(\.[a-z0-9\-]+)*\.[a-z]{2,}$' AND length(p) <= 120;
$function$
;

CREATE OR REPLACE FUNCTION public.api_datos(p_anio integer DEFAULT 2026, p_mes integer DEFAULT 9)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT jsonb_build_object(
    'cf', (SELECT coalesce(jsonb_agg(jsonb_build_object('c', concepto, 't', total, 'w', to_jsonb(semanas), 'f', coalesce(origen,'')) ORDER BY orden), '[]')
           FROM cashflow_semanal WHERE periodo = make_date(p_anio, p_mes, 1)),
    'ppto', (SELECT coalesce(jsonb_object_agg(tipo, v), '{}') FROM
              (SELECT tipo, jsonb_agg(importe ORDER BY mes) v FROM presupuesto WHERE anio = p_anio GROUP BY tipo) x),
    'cat', (SELECT coalesce(jsonb_object_agg(concepto, v), '{}') FROM
              (SELECT concepto, jsonb_agg(importe ORDER BY mes) v FROM conceptos_mensuales WHERE anio = p_anio GROUP BY concepto) x),
    'src', (SELECT coalesce(jsonb_object_agg(mes::text, v), '{}') FROM
              (SELECT mes, jsonb_object_agg(fuente, valor) v FROM cobertura_fuentes WHERE anio = p_anio GROUP BY mes) x),
    'mov', (SELECT coalesce(jsonb_agg(jsonb_build_object('d', to_char(m.fecha,'DD/MM'), 'c', m.concepto, 'i', m.importe,
              'imp', m.imputacion, 'cat', m.categoria, 'src', f.nombre) ORDER BY m.id), '[]')
            FROM movimientos m LEFT JOIN fuentes f ON f.id = m.fuente_id
            WHERE extract(year FROM m.fecha) = p_anio AND extract(month FROM m.fecha) = p_mes)
  );
$function$
;

CREATE OR REPLACE FUNCTION public.auth_sesion(p_token text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT jsonb_build_object('id', u.id, 'dni', u.dni, 'nombre', u.nombre, 'rol', u.rol, 'rol_nombre', r.nombre,
    'debe_cambiar_pass', u.debe_cambiar_pass, 'debe_verificar_mail', NOT u.email_verificado,
    'email_mascara', mail_mascara(CASE WHEN u.email_verificado THEN u.email END),
    'puede_cargar', r.puede_cargar, 'puede_ver_reportes', r.puede_ver_reportes,
    'puede_ver_auditoria', r.puede_ver_auditoria, 'puede_gestionar_usuarios', r.puede_gestionar_usuarios)
  FROM sesiones s JOIN usuarios u ON u.id = s.usuario_id JOIN roles r ON r.codigo = u.rol
  WHERE s.token_hash = encode(digest(p_token, 'sha256'), 'hex') AND s.expira_en > now() AND u.activo;
$function$
;

CREATE OR REPLACE FUNCTION public.auth_login(p_dni text, p_pass text, p_ip text DEFAULT NULL::text, p_agente text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE u usuarios; v_token text;
BEGIN
  SELECT * INTO u FROM usuarios WHERE dni = p_dni;
  IF NOT FOUND OR NOT u.activo THEN
    INSERT INTO auditoria(accion, detalle) VALUES ('login_error', jsonb_build_object('dni', p_dni, 'ip', p_ip));
    RETURN jsonb_build_object('ok', false, 'error', 'DNI o contraseña incorrectos');
  END IF;
  IF u.bloqueado_hasta > now() THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Usuario bloqueado temporalmente. Probá en unos minutos.');
  END IF;
  IF u.pass_hash <> crypt(p_pass, u.pass_hash) THEN
    UPDATE usuarios SET intentos_fallidos = intentos_fallidos + 1,
      bloqueado_hasta = CASE WHEN intentos_fallidos + 1 >= 5 THEN now() + interval '15 minutes' END WHERE id = u.id;
    INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (u.id, 'login_error', jsonb_build_object('ip', p_ip));
    RETURN jsonb_build_object('ok', false, 'error', 'DNI o contraseña incorrectos');
  END IF;
  v_token := encode(gen_random_bytes(32), 'hex');
  INSERT INTO sesiones(token_hash, usuario_id, expira_en, ip, agente)
    VALUES (encode(digest(v_token, 'sha256'), 'hex'), u.id, now() + interval '8 hours', p_ip, p_agente);
  UPDATE usuarios SET intentos_fallidos = 0, bloqueado_hasta = NULL, ultimo_login = now() WHERE id = u.id;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (u.id, 'login_ok', jsonb_build_object('ip', p_ip));
  RETURN jsonb_build_object('ok', true, 'token', v_token, 'debe_cambiar_pass', u.debe_cambiar_pass,
    'debe_verificar_mail', NOT u.email_verificado,
    'usuario', jsonb_build_object('nombre', u.nombre, 'rol', u.rol));
END $function$
;

CREATE OR REPLACE FUNCTION public.auth_logout(p_token text)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  DELETE FROM sesiones WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex');
$function$
;

CREATE OR REPLACE FUNCTION public.auth_cambiar_pass(p_token text, p_actual text, p_nueva text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE u usuarios;
BEGIN
  SELECT us.* INTO u FROM sesiones s JOIN usuarios us ON us.id = s.usuario_id
   WHERE s.token_hash = encode(digest(p_token, 'sha256'), 'hex') AND s.expira_en > now();
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Sesión vencida'); END IF;
  IF u.pass_hash <> crypt(p_actual, u.pass_hash) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'La contraseña actual no es correcta');
  END IF;
  IF length(p_nueva) < 8 OR p_nueva !~ '[A-Za-z]' OR p_nueva !~ '[0-9]' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Mínimo 8 caracteres, con letras y números');
  END IF;
  IF p_nueva = p_actual OR p_nueva = u.dni THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Elegí una contraseña distinta a la actual y a tu DNI');
  END IF;
  UPDATE usuarios SET pass_hash = crypt(p_nueva, gen_salt('bf', 10)), debe_cambiar_pass = false WHERE id = u.id;
  DELETE FROM sesiones WHERE usuario_id = u.id AND token_hash <> encode(digest(p_token, 'sha256'), 'hex');
  INSERT INTO auditoria(usuario_id, accion) VALUES (u.id, 'cambio_pass');
  RETURN jsonb_build_object('ok', true);
END $function$
;

CREATE OR REPLACE FUNCTION public.auth_blanquear(p_token text, p_dni text, p_temporal text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE yo jsonb;
BEGIN
  yo := auth_sesion(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_gestionar_usuarios')::boolean THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso');
  END IF;
  UPDATE usuarios SET pass_hash = crypt(p_temporal, gen_salt('bf', 10)), debe_cambiar_pass = true,
    intentos_fallidos = 0, bloqueado_hasta = NULL WHERE dni = p_dni;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'No existe ese DNI'); END IF;
  DELETE FROM sesiones WHERE usuario_id = (SELECT id FROM usuarios WHERE dni = p_dni);
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'blanqueo_pass', jsonb_build_object('dni', p_dni));
  RETURN jsonb_build_object('ok', true);
END $function$
;

CREATE OR REPLACE FUNCTION public.auth_recuperar_pedir(p_dni text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE u usuarios; v_codigo text; v_recientes int;
BEGIN
  SELECT * INTO u FROM usuarios WHERE dni = p_dni AND activo;
  IF NOT FOUND OR u.email IS NULL OR NOT u.email_verificado THEN
    RETURN jsonb_build_object('ok', true, 'enviar', false, 'sin_mail', FOUND);
  END IF;
  SELECT count(*) INTO v_recientes FROM recuperaciones
    WHERE usuario_id = u.id AND creado_en > now() - interval '1 hour';
  IF v_recientes >= 3 THEN
    INSERT INTO auditoria(usuario_id, accion) VALUES (u.id, 'recuperacion_limite');
    RETURN jsonb_build_object('ok', true, 'enviar', false);
  END IF;
  v_codigo := codigo_6();
  UPDATE recuperaciones SET usado = true WHERE usuario_id = u.id AND NOT usado;
  INSERT INTO recuperaciones(usuario_id, codigo_hash, expira_en)
    VALUES (u.id, crypt(v_codigo, gen_salt('bf', 8)), now() + interval '15 minutes');
  INSERT INTO auditoria(usuario_id, accion) VALUES (u.id, 'recuperacion_pedida');
  RETURN jsonb_build_object('ok', true, 'enviar', true, 'email', u.email, 'email_mascara', mail_mascara(u.email),
    'nombre', u.nombre, 'codigo', v_codigo);
END $function$
;

CREATE OR REPLACE FUNCTION public.auth_recuperar_confirmar(p_dni text, p_codigo text, p_nueva text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE u usuarios; r recuperaciones;
BEGIN
  SELECT * INTO u FROM usuarios WHERE dni = p_dni AND activo;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Código inválido o vencido'); END IF;
  SELECT * INTO r FROM recuperaciones WHERE usuario_id = u.id AND NOT usado AND expira_en > now()
    ORDER BY id DESC LIMIT 1;
  IF NOT FOUND OR r.intentos >= 5 THEN RETURN jsonb_build_object('ok', false, 'error', 'Código inválido o vencido'); END IF;
  IF r.codigo_hash <> crypt(p_codigo, r.codigo_hash) THEN
    UPDATE recuperaciones SET intentos = intentos + 1 WHERE id = r.id;
    RETURN jsonb_build_object('ok', false, 'error', 'Código inválido o vencido');
  END IF;
  IF length(p_nueva) < 8 OR p_nueva !~ '[A-Za-z]' OR p_nueva !~ '[0-9]' OR p_nueva = u.dni THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Mínimo 8 caracteres, con letras y números (y distinta a tu DNI)');
  END IF;
  UPDATE recuperaciones SET usado = true WHERE id = r.id;
  UPDATE usuarios SET pass_hash = crypt(p_nueva, gen_salt('bf', 10)), debe_cambiar_pass = false,
    intentos_fallidos = 0, bloqueado_hasta = NULL WHERE id = u.id;
  DELETE FROM sesiones WHERE usuario_id = u.id;
  INSERT INTO auditoria(usuario_id, accion) VALUES (u.id, 'recuperacion_ok');
  RETURN jsonb_build_object('ok', true);
END $function$
;

CREATE OR REPLACE FUNCTION public.auth_mail_registrar(p_token text, p_email text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE yo jsonb; v_email text := lower(trim(p_email)); v_codigo text; v_recientes int;
BEGIN
  yo := auth_sesion(p_token);
  IF yo IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Sesión vencida'); END IF;
  IF NOT mail_valido(v_email) THEN RETURN jsonb_build_object('ok', false, 'error', 'Ese mail no tiene un formato válido'); END IF;
  IF EXISTS (SELECT 1 FROM usuarios WHERE lower(email) = v_email AND email_verificado AND id <> (yo->>'id')::int) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Ese mail ya está registrado por otro usuario');
  END IF;
  SELECT count(*) INTO v_recientes FROM verificaciones_mail
    WHERE usuario_id = (yo->>'id')::int AND creado_en > now() - interval '1 hour';
  IF v_recientes >= 5 THEN RETURN jsonb_build_object('ok', false, 'error', 'Pediste muchos códigos. Probá en una hora.'); END IF;
  v_codigo := codigo_6();
  UPDATE verificaciones_mail SET usado = true WHERE usuario_id = (yo->>'id')::int AND NOT usado;
  INSERT INTO verificaciones_mail(usuario_id, email, codigo_hash, expira_en)
    VALUES ((yo->>'id')::int, v_email, crypt(v_codigo, gen_salt('bf', 8)), now() + interval '30 minutes');
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'mail_registrado', jsonb_build_object('email', v_email));
  RETURN jsonb_build_object('ok', true, 'email', v_email, 'nombre', yo->>'nombre', 'codigo', v_codigo);
END $function$
;

CREATE OR REPLACE FUNCTION public.auth_mail_confirmar(p_token text, p_codigo text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE yo jsonb; v verificaciones_mail;
BEGIN
  yo := auth_sesion(p_token);
  IF yo IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Sesión vencida'); END IF;
  SELECT * INTO v FROM verificaciones_mail WHERE usuario_id = (yo->>'id')::int AND NOT usado AND expira_en > now()
    ORDER BY id DESC LIMIT 1;
  IF NOT FOUND OR v.intentos >= 5 THEN RETURN jsonb_build_object('ok', false, 'error', 'Código vencido. Pedí uno nuevo.'); END IF;
  IF v.codigo_hash <> crypt(trim(p_codigo), v.codigo_hash) THEN
    UPDATE verificaciones_mail SET intentos = intentos + 1 WHERE id = v.id;
    RETURN jsonb_build_object('ok', false, 'error', 'El código no coincide');
  END IF;
  UPDATE verificaciones_mail SET usado = true WHERE id = v.id;
  UPDATE usuarios SET email = v.email, email_verificado = true, email_verificado_en = now() WHERE id = (yo->>'id')::int;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'mail_verificado', jsonb_build_object('email', v.email));
  RETURN jsonb_build_object('ok', true, 'email_mascara', mail_mascara(v.email));
END $function$
;

-- alta manual de usuarios (desde la consola de Neon): queda con clave temporal y debe cambiarla al entrar
CREATE OR REPLACE FUNCTION public.usuario_alta(p_dni text, p_nombre text, p_rol text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  INSERT INTO usuarios(dni, nombre, rol, pass_hash, debe_cambiar_pass, email, email_verificado)
  VALUES (p_dni, p_nombre, p_rol, crypt('12345', gen_salt('bf', 10)), true, NULL, false);
  RETURN 'Alta OK: ' || p_nombre || ' (' || p_rol || ')';
END $function$
;
