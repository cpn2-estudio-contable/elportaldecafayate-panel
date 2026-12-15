-- 16 · Las dos planillas MODELO BASE pasan a la plataforma: cada uno carga lo suyo y el otro lo ve al instante.
-- Aditiva e idempotente: crea tablas, columnas, funciones y triggers. No borra datos.
-- Se corre como portal_owner después de 15_playeros_cuentas.sql.
-- Los datos de 2026 se migraron una sola vez con un script local (no va al repo: tiene datos de la empresa).
--
-- Qué hacía cada planilla y dónde queda:
--   Caja (MODELO BASE · hoja base): libro de la caja de la playa. Recibe los sobres (tiradas) de cada turno,
--     paga gastos en efectivo, deposita (Refinor, Servicio San Roque, Santa María, acreedores) y cuenta los billetes.
--       -> movimientos (fuente "Caja Playa", con saldo), caja_arqueos, depositos. También carga la caja del Refishop.
--   Administración (MODELO BASE · hoja BASE y anexas): arma el turno (efectivo + tarjetas + QR + extracción de efectivo),
--     los remitos por cliente, las cobranzas por transferencia, el faltante/sobrante de cada playero, lo que se paga
--     por banco (sueldos, pan, residuos, honorarios, débitos de préstamos), los pagos a proveedores desde el banco
--     y los préstamos recibidos y otorgados con sus cheques.
--       -> cierres_turno / cierre_cobros / cierre_remitos / cliente_cobranzas / cierre_diferencias,
--          movimientos (fuente "Administración · banco", sin saldo de caja), depositos (sale_de_caja = false),
--          prestamos / prestamo_movimientos, precios_combustible.
--
-- Trabajo en conjunto (avisos): lo que carga uno y le importa al otro le aparece en "Avisos":
--   * Administración confirma un cierre con tiradas -> a quien lleva la caja: "hay tiradas por recibir".
--   * La caja deposita efectivo -> a quien lleva los bancos: "controlá el depósito en el extracto".
--   * Pase entre cajas (Refishop <-> Playa) -> se crea solo el ingreso en la otra caja.
--   * Cobranza en efectivo de un cliente con cuenta corriente -> se suma sola a la cuenta del cliente.
--   * Devolución / préstamo recibido en caja -> se suma solo al préstamo.
--   * Arqueo o cierre con diferencia mayor a la tolerancia -> al auditor.
--   * Cheques de préstamos que vencen en 7 días -> a quien lleva préstamos (aviso calculado).
BEGIN;

-- ===================== usuarios: se admite un solo nombre =====================
CREATE OR REPLACE FUNCTION usuario_crear(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_dni text := regexp_replace(coalesce(p->>'dni', ''), '[^0-9]', '', 'g');
  v_nombre text := regexp_replace(trim(coalesce(p->>'nombre', '')), '\s+', ' ', 'g'); v_rol text := coalesce(p->>'rol', 'operario'); v_id int;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_gestionar_usuarios')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF v_dni !~ '^[0-9]{7,8}$' THEN RETURN jsonb_build_object('ok', false, 'error', 'El DNI tiene que tener 7 u 8 números'); END IF;
  IF length(v_nombre) < 3 THEN RETURN jsonb_build_object('ok', false, 'error', 'Poné el nombre (y el apellido si lo tenés)'); END IF;
  IF NOT EXISTS (SELECT 1 FROM roles WHERE codigo = v_rol) THEN RETURN jsonb_build_object('ok', false, 'error', 'Rol inválido'); END IF;
  IF EXISTS (SELECT 1 FROM usuarios WHERE dni = v_dni) THEN RETURN jsonb_build_object('ok', false, 'error', 'Ya existe un usuario con ese DNI'); END IF;
  INSERT INTO usuarios(dni, nombre, rol, pass_hash, debe_cambiar_pass, email, email_verificado)
    VALUES (v_dni, left(initcap(v_nombre), 80), v_rol, crypt('12345', gen_salt('bf', 10)), true, NULL, false)
    RETURNING id INTO v_id;
  INSERT INTO auditoria(usuario_id, accion, detalle)
    VALUES ((yo->>'id')::int, 'usuario_alta', jsonb_build_object('id', v_id, 'dni', v_dni, 'rol', v_rol));
  RETURN jsonb_build_object('ok', true, 'id', v_id);
END $f$;

-- Los usuarios nuevos se dan de alta desde Configuración (usuario_crear); los datos de personas no van en el repositorio.

-- ===================== fuentes: nombres de trabajo y si llevan saldo de caja =====================
ALTER TABLE fuentes ADD COLUMN IF NOT EXISTS lleva_saldo boolean NOT NULL DEFAULT true;
UPDATE fuentes SET nombre = 'Caja Playa'                 WHERE id = 1 AND nombre = 'Caja Base Emi';
UPDATE fuentes SET nombre = 'Caja Refishop'              WHERE id = 2 AND nombre = 'Caja Base Refishop';
UPDATE fuentes SET nombre = 'Administración · banco', lleva_saldo = false WHERE id = 3 AND nombre = 'Caja Base Vivi';
UPDATE fuentes SET lleva_saldo = false WHERE tipo = 'banco';

CREATE TABLE IF NOT EXISTS caja_saldos_iniciales (
  fuente_id int NOT NULL REFERENCES fuentes(id),
  fecha date NOT NULL,                          -- saldo al EMPEZAR ese día
  saldo numeric(16,2) NOT NULL,
  observacion text,
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (fuente_id, fecha),
  CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);

-- ===================== terceros: a quién se deposita / quién presta =====================
CREATE TABLE IF NOT EXISTS terceros (
  id serial PRIMARY KEY,
  nombre text NOT NULL UNIQUE,
  alias text[] NOT NULL DEFAULT '{}',
  tipo text NOT NULL DEFAULT 'proveedor' CHECK (tipo IN ('proveedor','acreedor','socio','cuenta_propia','otro')),
  activo boolean NOT NULL DEFAULT true,
  creado_en timestamptz NOT NULL DEFAULT now()
);
INSERT INTO terceros(nombre, alias, tipo) VALUES
  ('Refinor · deuda publicada', '{"DEUDA PUBLICADA","DEUDA PUB","DP EPC","DP. EPC","D. PUBLICADA","DEP DEUDA PUBLICADA REFINOR"}', 'proveedor'),
  ('Refinería del Norte (Refinor)', '{"REFINERIA DEL NORTE","REFINOR","REFINOR DEL NORTE"}', 'proveedor'),
  ('Servicio San Roque', '{"SSR","SERV SAN ROQUE","SERVICIO SAN ROQUE","A CTA SSR"}', 'acreedor'),
  ('Santa María', '{"STA MARIA","STA. MARIA","S. MARIA","SANTA MARIA"}', 'proveedor'),
  ('Cuenta El Portal de Cafayate', '{"EL PORTAL DE CAFAYATE","CTA EL PORTAL","BCO CTA EL PORTAL"}', 'cuenta_propia')
ON CONFLICT (nombre) DO NOTHING;

-- ===================== perfiles: qué formularios y qué cajas ve cada usuario =====================
CREATE TABLE IF NOT EXISTS formularios_carga (
  codigo text PRIMARY KEY,
  nombre text NOT NULL,
  descripcion text,
  orden int NOT NULL DEFAULT 100
);
INSERT INTO formularios_carga(codigo, nombre, descripcion, orden) VALUES
  ('caja',      'Caja',                         'Libro de caja: ingresos, gastos, pases entre cajas, depósitos y tiradas por recibir', 10),
  ('arqueo',    'Arqueo',                       'Conteo de billetes contra el saldo de la caja', 15),
  ('cierre',    'Cierre de turno',              'PDF de Z-System: tiradas, tarjetas, remitos, gastos y litros', 20),
  ('playa',     'Playeros, clientes y gastos',  'Rendiciones por playero, cuenta corriente de clientes y cobranzas', 25),
  ('banco',     'Bancos',                       'Extractos de Banco Macro y Nación', 30),
  ('pagos',     'Administración · banco',       'Pagos por banco (sueldos, honorarios, débitos), depósitos a proveedores y control de depósitos de caja', 35),
  ('prestamos', 'Préstamos y cheques',          'Préstamos recibidos y otorgados: entregas, devoluciones, intereses y cheques', 40),
  ('precios',   'Precios de combustible',       'Cambios de precio por producto', 45),
  ('stock',     'Stock',                        'Stock de combustible', 50),
  ('seg',       'Seguimiento de cobros',        'Lo vendido con tarjeta contra lo acreditado en el banco', 55)
ON CONFLICT (codigo) DO UPDATE SET nombre = EXCLUDED.nombre, descripcion = EXCLUDED.descripcion, orden = EXCLUDED.orden;

CREATE TABLE IF NOT EXISTS perfiles_carga (
  usuario_id int PRIMARY KEY REFERENCES usuarios(id),
  formularios text[] NOT NULL DEFAULT '{}',
  fuentes int[] NOT NULL DEFAULT '{}',          -- cajas que puede cargar
  actualizado_por int REFERENCES usuarios(id),
  actualizado_en timestamptz NOT NULL DEFAULT now()
);
-- El perfil de cada usuario se arma desde Configuración (perfil_guardar). Ejemplo: el de caja ve {caja,arqueo,stock} con
-- Caja Playa y Caja Refishop; el de administración, {cierre,playa,banco,pagos,prestamos,precios,stock,seg} con Administración · banco.

-- perfil efectivo: auditor ve todo; operario sin perfil, lo de antes (cierre, bancos, stock, playa, cobros) y las cajas no reservadas
CREATE OR REPLACE FUNCTION perfil_de(p_usuario int, p_aud boolean, OUT formularios text[], OUT fuentes int[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
BEGIN
  IF p_aud THEN
    formularios := ARRAY(SELECT codigo FROM formularios_carga ORDER BY orden);
    fuentes := ARRAY(SELECT id FROM fuentes WHERE activo ORDER BY id);
    RETURN;
  END IF;
  SELECT pc.formularios, pc.fuentes INTO formularios, fuentes FROM perfiles_carga pc WHERE pc.usuario_id = p_usuario;
  IF NOT FOUND THEN
    formularios := '{cierre,banco,stock,playa,seg}';
    fuentes := ARRAY(SELECT id FROM fuentes WHERE activo AND NOT solo_auditor ORDER BY id);
  END IF;
END $f$;

-- ===================== conceptos: alias (cómo aparecían en las planillas) y los que faltaban =====================
ALTER TABLE conceptos_carga ADD COLUMN IF NOT EXISTS alias text[] NOT NULL DEFAULT '{}';
ALTER TABLE conceptos_carga ADD COLUMN IF NOT EXISTS pide_cliente boolean NOT NULL DEFAULT false;
ALTER TABLE conceptos_carga ADD COLUMN IF NOT EXISTS pide_tercero boolean NOT NULL DEFAULT false;
ALTER TABLE conceptos_carga ADD COLUMN IF NOT EXISTS pide_prestamo boolean NOT NULL DEFAULT false;
ALTER TABLE conceptos_carga ADD COLUMN IF NOT EXISTS pide_destino boolean NOT NULL DEFAULT false;   -- pase entre cajas
ALTER TABLE conceptos_carga ADD COLUMN IF NOT EXISTS pide_sentido boolean NOT NULL DEFAULT false;   -- ajuste: entra o sale

INSERT INTO conceptos_carga(nombre, tipo, categoria, linea_cf, comportamiento, naturaleza, frecuencia, centro,
  controlable, pide_observacion, pide_turno, quien_carga, ayuda, orden) VALUES
 ('VENTA GARRAFAS','ingreso','OTRAS VENTAS','Ventas tienda/lubricantes','no_aplica','comercial','eventual','Playa',false,false,false,'operario',NULL,15),
 ('VENTA HIELO','ingreso','OTRAS VENTAS','Ventas tienda/lubricantes','no_aplica','comercial','eventual','Playa',false,false,false,'operario',NULL,16),
 ('VENTA PELOTAS','ingreso','OTRAS VENTAS','Ventas tienda/lubricantes','no_aplica','comercial','eventual','Playa',false,false,false,'operario',NULL,17),
 ('COBRANZA CLIENTE CTA CTE','ingreso','COBRANZAS','Cobranzas cuenta corriente','no_aplica','comercial','diaria','Playa',false,false,false,'operario','Pago de un cliente con cuenta corriente. Se suma sola a su cuenta',18),
 ('APORTE DE SOCIOS','ingreso','APORTES DE SOCIOS','Aportes / Retiros socios','no_aplica','financiero','eventual','General',false,true,false,'operario','Qué socio aporta y para qué',90),
 ('PRÉSTAMO RECIBIDO','ingreso','PRÉSTAMOS','Préstamos recibidos','no_aplica','financiero','eventual','General',false,false,false,'operario','Plata que presta un tercero (un acreedor o un proveedor). Elegí el préstamo',91),
 ('PRÉSTAMO OTORGADO','egreso','PRÉSTAMOS','Préstamos otorgados','no_aplica','financiero','eventual','General',false,true,false,'operario','Plata o cheques que el Portal le presta a un tercero (un proveedor o un particular)',93),
 ('DEVOLUCIÓN PRÉSTAMO','egreso','PRÉSTAMOS','Pago préstamo NO bancario','no_aplica','financiero','eventual','General',false,false,false,'operario','Devolución de un préstamo de un tercero. Elegí el préstamo',92),
 ('AJUSTE DE CAJA','interno','NO USAR',NULL,'no_aplica','interno','eventual','General',false,true,false,'operario','Corrección de caja (sobrante, reverso de un cobro que vino por transferencia…). Explicá el motivo',82),
 ('ADELANTO DE SUELDO','egreso','SALARIOS','Sueldos + Cargas Sociales','fijo','operativo','eventual','Playa',false,true,false,'operario','Poné el nombre del empleado',33),
 ('SALARIO REFISHOP','egreso','SALARIOS','Sueldos + Cargas Sociales','fijo','operativo','quincenal','Refishop',false,true,false,'operario','Poné el nombre del empleado',34),
 ('LIMPIEZA','egreso','OTROS','Varios','variable','operativo','eventual','General',true,false,false,'operario',NULL,48),
 ('VIÁTICOS','egreso','OTROS','Varios','variable','operativo','eventual','General',true,true,false,'operario','De quién y para qué',49),
 ('MUEBLES Y ÚTILES','egreso','PROYECTO','Proyecto de Inversión','no_aplica','inversion','eventual','General',true,false,false,'operario',NULL,72),
 ('RECOLECCIÓN DE RESIDUOS','egreso','SERVICIOS','Servicios (luz,agua,teléfono)','fijo','operativo','mensual','General',false,false,false,'operario',NULL,42),
 ('PAN Y MERIENDA PLAYA','egreso','OTROS','Varios','variable','operativo','diaria','Playa',true,false,false,'operario',NULL,47),
 ('ACREDITACIÓN DE VENTAS','interno','NO USAR',NULL,'no_aplica','interno','diaria','General',false,false,false,'operario','Lo que entra al banco de Mercado Pago, Naranja, Payway: ya está contado en el turno',83)
ON CONFLICT (nombre) DO NOTHING;
UPDATE conceptos_carga SET pide_cliente = true WHERE nombre = 'COBRANZA CLIENTE CTA CTE';
UPDATE conceptos_carga SET pide_prestamo = true WHERE nombre IN ('PRÉSTAMO RECIBIDO','DEVOLUCIÓN PRÉSTAMO');
UPDATE conceptos_carga SET pide_tercero = true WHERE nombre = 'DEPÓSITO';
UPDATE conceptos_carga SET pide_destino = true WHERE nombre = 'TRANSFERENCIA ENTRE CAJAS';
UPDATE conceptos_carga SET pide_sentido = true WHERE nombre = 'AJUSTE DE CAJA';
UPDATE conceptos_carga SET pide_turno = true, pide_cliente = false WHERE nombre IN ('VENTAS TURNO 1','VENTAS TURNO 2','VENTAS TURNO 3');
-- variantes que tenían las planillas (las usa la migración y la IA para reconocerlas)
UPDATE conceptos_carga c SET alias = x.a FROM (VALUES
  ('VENTAS TURNO 1', '{"VENTA TURNO 1","VENTAS TUNRO 1","VENATAS TURNO 1","VENTAS T/1","TURNO 1"}'::text[]),
  ('VENTAS TURNO 2', '{"VENTA TURNO 2","VENTAS TUNRO 2","VENTAS TURN0 2"}'),
  ('VENTAS TURNO 3', '{"VENTA TURNO 3","VENTAS TUNRO 3","VENTASTURNO 3"}'),
  ('PROYECTO DE INVERSIÓN', '{"PROYECTO DE INVERSION","PROYECTO DE INVERISON"}'),
  ('DEPÓSITO', '{"DEPOSITO","´DEPOSITO","DEP"}'),
  ('SALARIO OPER', '{"SALARIO OPE","SALARIO OPERARIO","SUELDO OPER","SUELDO OPERARIO","SALARIOS OPER"}'),
  ('SALARIO ADM', '{"SALARIO ADMINISTRATIVO","SUELDO ADM","SUELDO ADMINISTRA","SALARIO ADM PLAYA"}'),
  ('LIBRERÍA', '{"LIBRERIA"}'), ('VIÁTICOS', '{"VIATICOS","VIATICOS GUSTAVO"}'),
  ('COMPRA GARRAFAS', '{"COMPRA GARRAFA","GARRAFA","GAS"}'), ('COMPRA HIELO', '{"HIELO"}'),
  ('COMPRA LEÑA', '{"COMPRA LEÑA/CARBON","COMPRA CARBON"}'),
  ('TRANSFERENCIA ENTRE CAJAS', '{"NO USAR","REFI A PLAYA","PLAYA A REFI","CAJA REFISHOP","CAJA REFI"}'),
  ('HIGIENE Y SEGURIDAD', '{"SEGURIDAD E HIGIENE"}'), ('VENTA LUBRICANTES', '{"VENTAS LUBRICANTES","CAJA LUBRICANTES","LUBRICANTES"}')
) x(n, a) WHERE c.nombre = x.n AND c.alias = '{}';

-- ===================== movimientos: con quién y de qué turno =====================
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS playero_id int REFERENCES playeros(id);
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS cliente_id int REFERENCES clientes_remito(id);
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS tercero_id int REFERENCES terceros(id);
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS cierre_id bigint REFERENCES cierres_turno(id);
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS par_id bigint REFERENCES movimientos(id);          -- la otra punta de un pase entre cajas
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS prestamo_id int;                                   -- FK más abajo
ALTER TABLE movimientos ADD COLUMN IF NOT EXISTS hora timestamptz;                                 -- orden dentro del día (lo migrado: fila de la planilla)
CREATE INDEX IF NOT EXISTS movimientos_fuente_fecha ON movimientos(fuente_id, fecha) WHERE estado <> 'anulado';

-- lote y autor en las tablas de cierres y cobranzas (lo migrado queda identificado)
ALTER TABLE cierres_turno     ADD COLUMN IF NOT EXISTS lote_id int REFERENCES lotes_carga(id);
ALTER TABLE cliente_cobranzas ADD COLUMN IF NOT EXISTS lote_id int REFERENCES lotes_carga(id);
ALTER TABLE cliente_cobranzas ADD COLUMN IF NOT EXISTS movimiento_id bigint REFERENCES movimientos(id);
ALTER TABLE cierre_tiradas    ADD COLUMN IF NOT EXISTS movimiento_id bigint REFERENCES movimientos(id);
CREATE INDEX IF NOT EXISTS cierre_tiradas_sin_recibir ON cierre_tiradas(cierre_id) WHERE movimiento_id IS NULL;

-- faltante / sobrante de cada playero en el turno (la hoja FALT-SOBR)
CREATE TABLE IF NOT EXISTS cierre_diferencias (
  id bigserial PRIMARY KEY,
  cierre_id bigint REFERENCES cierres_turno(id) ON DELETE CASCADE,
  fecha date NOT NULL, turno text NOT NULL,
  playero_id int NOT NULL REFERENCES playeros(id),
  importe numeric(16,2) NOT NULL,               -- negativo = faltante
  nota text,
  cargado_por int NOT NULL REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  creado_en timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS cierre_diferencias_playero ON cierre_diferencias(playero_id, fecha);

-- ===================== arqueos =====================
CREATE TABLE IF NOT EXISTS caja_arqueos (
  id bigserial PRIMARY KEY,
  fuente_id int NOT NULL REFERENCES fuentes(id),
  fecha date NOT NULL,
  billetes jsonb NOT NULL DEFAULT '{}',         -- {"20000": 21, "10000": 30, ...}
  otros numeric(16,2) NOT NULL DEFAULT 0,       -- monedas, cheques, vales
  total numeric(16,2) NOT NULL,
  saldo_sistema numeric(16,2),
  diferencia numeric(16,2),
  observacion text,
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);
CREATE INDEX IF NOT EXISTS caja_arqueos_fuente ON caja_arqueos(fuente_id, fecha);

-- ===================== préstamos y cheques =====================
CREATE TABLE IF NOT EXISTS prestamos (
  id serial PRIMARY KEY,
  tercero_id int NOT NULL REFERENCES terceros(id),
  sentido text NOT NULL DEFAULT 'recibido' CHECK (sentido IN ('recibido','otorgado')),
  moneda text NOT NULL DEFAULT 'ARS' CHECK (moneda IN ('ARS','USD')),
  fecha date NOT NULL,
  descripcion text NOT NULL,
  estado text NOT NULL DEFAULT 'vigente' CHECK (estado IN ('vigente','cancelado')),
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);
CREATE TABLE IF NOT EXISTS prestamo_movimientos (
  id bigserial PRIMARY KEY,
  prestamo_id int NOT NULL REFERENCES prestamos(id) ON DELETE CASCADE,
  fecha date NOT NULL,
  tipo text NOT NULL CHECK (tipo IN ('entrega','devolucion','compensacion','interes','ajuste')),
  importe numeric(16,2) NOT NULL,               -- siempre positivo salvo ajuste
  medio text,                                   -- efectivo, transferencia, cheque, depósito
  cheque_numero text,
  cheque_vencimiento date,
  cheque_estado text CHECK (cheque_estado IN ('pendiente','pagado','compensado')),
  descripcion text,
  movimiento_id bigint REFERENCES movimientos(id),
  deposito_id bigint,
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  anulado_en timestamptz, anulado_por int REFERENCES usuarios(id),
  CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL),
  CHECK (tipo = 'ajuste' OR importe > 0)
);
CREATE INDEX IF NOT EXISTS prestamo_mov_prest ON prestamo_movimientos(prestamo_id, fecha);
CREATE INDEX IF NOT EXISTS prestamo_mov_cheques ON prestamo_movimientos(cheque_vencimiento) WHERE cheque_estado = 'pendiente';
DO $$ BEGIN
  ALTER TABLE movimientos ADD CONSTRAINT movimientos_prestamo_fk FOREIGN KEY (prestamo_id) REFERENCES prestamos(id);
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- ===================== depósitos (de caja o desde el banco) =====================
CREATE TABLE IF NOT EXISTS depositos (
  id bigserial PRIMARY KEY,
  fecha date NOT NULL,
  importe numeric(16,2) NOT NULL CHECK (importe > 0),
  sale_de_caja boolean NOT NULL,                -- true: efectivo de una caja. false: pago desde el banco
  fuente_id int REFERENCES fuentes(id),
  tercero_id int REFERENCES terceros(id),
  destino_texto text,                           -- como lo escribieron
  comprobante text,
  observacion text,
  movimiento_id bigint UNIQUE REFERENCES movimientos(id),
  prestamo_id int REFERENCES prestamos(id),
  estado text NOT NULL DEFAULT 'confirmado' CHECK (estado IN ('confirmado','anulado')),
  controlado_por int REFERENCES usuarios(id),   -- quien lo vio en el extracto
  controlado_en timestamptz,
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);
CREATE INDEX IF NOT EXISTS depositos_fecha ON depositos(fecha);
DO $$ BEGIN
  ALTER TABLE prestamo_movimientos ADD CONSTRAINT prestamo_mov_deposito_fk FOREIGN KEY (deposito_id) REFERENCES depositos(id);
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- ===================== precios de combustible =====================
CREATE TABLE IF NOT EXISTS precios_combustible (
  id bigserial PRIMARY KEY,
  producto_id int NOT NULL REFERENCES productos_combustible(id),
  desde date NOT NULL,
  turno text,                                   -- turno desde el que rige (como lo anotaban: "4/12 T2")
  precio numeric(12,2) NOT NULL CHECK (precio > 0),
  cargado_por int REFERENCES usuarios(id),
  lote_id int REFERENCES lotes_carga(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  CHECK (cargado_por IS NOT NULL OR lote_id IS NOT NULL)
);
CREATE UNIQUE INDEX IF NOT EXISTS precios_combustible_unico ON precios_combustible(producto_id, desde, coalesce(turno, ''));
UPDATE productos_combustible p SET alias = p.alias || array(SELECT unnest(x.nuevos) EXCEPT SELECT unnest(p.alias))
  FROM (VALUES ('Nafta Súper', '{SM}'::text[]), ('Nafta Premium', '{NPM}'::text[]), ('Gasoil', '{DM}'::text[]), ('Gasoil Premium', '{DPM}'::text[])) x(nombre, nuevos)
 WHERE p.nombre = x.nombre;

-- ===================== avisos entre usuarios =====================
CREATE TABLE IF NOT EXISTS avisos (
  id bigserial PRIMARY KEY,
  para_formulario text REFERENCES formularios_carga(codigo),   -- lo ve quien tiene ese formulario en su perfil
  para_usuario int REFERENCES usuarios(id),
  para_auditor boolean NOT NULL DEFAULT false,
  tipo text NOT NULL,
  titulo text NOT NULL,
  detalle text,
  ref jsonb,
  creado_por int REFERENCES usuarios(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  resuelto_en timestamptz
);
CREATE INDEX IF NOT EXISTS avisos_abiertos ON avisos(creado_en) WHERE resuelto_en IS NULL;
CREATE TABLE IF NOT EXISTS avisos_leidos (
  aviso_id bigint NOT NULL REFERENCES avisos(id) ON DELETE CASCADE,
  usuario_id int NOT NULL REFERENCES usuarios(id),
  leido_en timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (aviso_id, usuario_id)
);

CREATE OR REPLACE FUNCTION aviso_crear(p_form text, p_tipo text, p_titulo text, p_detalle text, p_ref jsonb, p_por int,
  p_auditor boolean DEFAULT false, p_usuario int DEFAULT NULL) RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = public
AS $f$
  INSERT INTO avisos(para_formulario, para_usuario, para_auditor, tipo, titulo, detalle, ref, creado_por)
  VALUES (p_form, p_usuario, p_auditor, p_tipo, left(p_titulo, 200), left(p_detalle, 1000), p_ref, p_por) RETURNING id
$f$;

-- no avisar durante la migración (la corre portal_owner con esta variable)
CREATE OR REPLACE FUNCTION migrando() RETURNS boolean LANGUAGE sql STABLE
AS $f$ SELECT coalesce(current_setting('portal.migrando', true), '') = 'si' $f$;

-- Administración confirma un cierre con tiradas -> la caja tiene tiradas por recibir
CREATE OR REPLACE FUNCTION avisar_tiradas() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE r record;
BEGIN
  IF migrando() THEN RETURN NULL; END IF;
  FOR r IN SELECT c.id, c.fecha, c.turno, c.cargado_por, count(*) n, sum(t.importe) imp
             FROM nuevas t JOIN cierres_turno c ON c.id = t.cierre_id WHERE t.movimiento_id IS NULL GROUP BY 1, 2, 3, 4 LOOP
    PERFORM aviso_crear('caja', 'tiradas', 'Tiradas por recibir: ' || to_char(r.fecha, 'DD/MM') || ' · ' || r.turno,
      r.n || ' tirada' || CASE WHEN r.n > 1 THEN 's' ELSE '' END || ' por $ ' || num_ar(r.imp) || '. Confirmá que llegaron a la caja.',
      jsonb_build_object('cierre_id', r.id), r.cargado_por);
  END LOOP;
  RETURN NULL;
END $f$;
DROP TRIGGER IF EXISTS avisar_tiradas ON cierre_tiradas;
CREATE TRIGGER avisar_tiradas AFTER INSERT ON cierre_tiradas REFERENCING NEW TABLE AS nuevas
  FOR EACH STATEMENT EXECUTE FUNCTION avisar_tiradas();

-- cierre con faltante grande -> auditor
CREATE OR REPLACE FUNCTION avisar_cierre() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
BEGIN
  IF migrando() THEN RETURN NEW; END IF;
  IF abs(coalesce(NEW.diferencia_caja, 0)) > coalesce((param('tolerancia_caja'))::text::numeric, 500) THEN
    PERFORM aviso_crear(NULL, 'cierre_diferencia', CASE WHEN NEW.diferencia_caja < 0 THEN 'Faltante' ELSE 'Sobrante' END ||
      ' de $ ' || num_ar(abs(NEW.diferencia_caja)) || ' · ' || to_char(NEW.fecha, 'DD/MM') || ' ' || NEW.turno,
      coalesce('Responsable: ' || NEW.responsable, NULL), jsonb_build_object('cierre_id', NEW.id), NEW.cargado_por, true);
  END IF;
  RETURN NEW;
END $f$;
DROP TRIGGER IF EXISTS avisar_cierre ON cierres_turno;
CREATE TRIGGER avisar_cierre AFTER INSERT ON cierres_turno FOR EACH ROW EXECUTE FUNCTION avisar_cierre();

-- anular un movimiento de caja: arrastra su depósito, su cobranza, su movimiento de préstamo, la otra punta del pase y libera la tirada
CREATE OR REPLACE FUNCTION movimiento_anulado() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
BEGIN
  IF NEW.estado = 'anulado' AND OLD.estado <> 'anulado' THEN
    UPDATE depositos SET estado = 'anulado' WHERE movimiento_id = NEW.id AND estado <> 'anulado';
    UPDATE cliente_cobranzas SET anulado_en = now(), anulado_por = NEW.revisado_por WHERE movimiento_id = NEW.id AND anulado_en IS NULL;
    UPDATE prestamo_movimientos SET anulado_en = now(), anulado_por = NEW.revisado_por WHERE movimiento_id = NEW.id AND anulado_en IS NULL;
    UPDATE cierre_tiradas SET movimiento_id = NULL WHERE movimiento_id = NEW.id;
    UPDATE movimientos SET estado = 'anulado', nota_revision = coalesce(NEW.nota_revision, 'Se anuló la otra punta del pase'),
           revisado_por = NEW.revisado_por, revisado_en = now()
     WHERE estado <> 'anulado' AND (id = NEW.par_id OR par_id = NEW.id);
  END IF;
  RETURN NEW;
END $f$;
DROP TRIGGER IF EXISTS movimiento_anulado ON movimientos;
CREATE TRIGGER movimiento_anulado AFTER UPDATE OF estado ON movimientos FOR EACH ROW EXECUTE FUNCTION movimiento_anulado();

-- ===================== utilidades de caja =====================
-- saldo de una caja al EMPEZAR p_fecha
CREATE OR REPLACE FUNCTION caja_saldo_al(p_fuente int, p_fecha date) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$
  WITH base AS (SELECT fecha, saldo FROM caja_saldos_iniciales WHERE fuente_id = p_fuente AND fecha <= p_fecha ORDER BY fecha DESC LIMIT 1)
  SELECT coalesce((SELECT saldo FROM base), 0) + coalesce((SELECT sum(importe) FROM movimientos
     WHERE fuente_id = p_fuente AND estado <> 'anulado' AND fecha < p_fecha
       AND fecha >= coalesce((SELECT fecha FROM base), '1900-01-01')), 0)
$f$;

CREATE OR REPLACE FUNCTION turno_n(p_turno text) RETURNS int LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $f$ SELECT coalesce((SELECT i::int FROM jsonb_array_elements_text(param('turnos')) WITH ORDINALITY t(v, i) WHERE v = p_turno),
                       nullif(substring(coalesce(p_turno, '') FROM '\d'), '')::int) $f$;

-- ===================== perfil: qué ve el usuario al entrar =====================
CREATE OR REPLACE FUNCTION perfil_carga(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; v_uid int; pf record;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int;
  SELECT * INTO pf FROM perfil_de(v_uid, aud);
  RETURN jsonb_build_object('ok', true, 'hoy', hoy_ar(), 'auditor', aud,
    'formularios', (SELECT coalesce(jsonb_agg(jsonb_build_object('codigo', codigo, 'nombre', nombre, 'descripcion', descripcion) ORDER BY orden), '[]')
                    FROM formularios_carga WHERE codigo = ANY(pf.formularios)),
    'fuentes', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'nombre', f.nombre, 'centro', f.centro, 'lleva_saldo', f.lleva_saldo,
                    'saldo', CASE WHEN f.lleva_saldo THEN caja_saldo_al(f.id, hoy_ar() + 1) END) ORDER BY f.id), '[]')
                FROM fuentes f WHERE f.id = ANY(pf.fuentes) AND f.activo),
    'cajas_destino', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre) ORDER BY id), '[]')
                FROM fuentes WHERE activo AND tipo = 'caja'),
    'conceptos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'nombre', c.nombre, 'tipo', c.tipo, 'centro', c.centro, 'ayuda', c.ayuda,
                    'pide_observacion', c.pide_observacion, 'pide_comprobante', c.pide_comprobante, 'pide_turno', c.pide_turno,
                    'pide_cliente', c.pide_cliente, 'pide_tercero', c.pide_tercero, 'pide_prestamo', c.pide_prestamo,
                    'pide_destino', c.pide_destino, 'pide_sentido', c.pide_sentido) ORDER BY c.orden, c.nombre), '[]')
                  FROM conceptos_carga c WHERE c.activo AND (aud OR c.quien_carga = 'operario')),
    'turnos', param('turnos'),
    'clientes', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre) ORDER BY nombre), '[]') FROM clientes_remito WHERE activo),
    'playeros', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre) ORDER BY nombre), '[]') FROM playeros WHERE activo),
    'terceros', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre, 'tipo', tipo) ORDER BY nombre), '[]') FROM terceros WHERE activo),
    'prestamos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'nombre', t.nombre || ' · ' || pr.descripcion, 'moneda', pr.moneda) ORDER BY t.nombre, pr.fecha), '[]')
                  FROM prestamos pr JOIN terceros t ON t.id = pr.tercero_id WHERE pr.estado = 'vigente'),
    'productos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', pc.id, 'nombre', pc.nombre,
                    'precio', (SELECT precio FROM precios_combustible x WHERE x.producto_id = pc.id ORDER BY desde DESC, id DESC LIMIT 1)) ORDER BY orden), '[]')
                  FROM productos_combustible pc WHERE activo),
    'billetes', '[20000,10000,2000,1000,500,200,100,50,20,10]'::jsonb,
    'tolerancia_caja', param('tolerancia_caja'),
    'avisos_sin_leer', (avisos_json(v_uid, aud, pf.formularios)->>'sin_leer')::int);
END $f$;

-- avisos guardados + avisos calculados (cheques por vencer, tiradas por recibir, depósitos sin controlar)
CREATE OR REPLACE FUNCTION avisos_json(p_uid int, p_aud boolean, p_forms text[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE guardados jsonb; calc jsonb := '[]'; n int; imp numeric; r record;
BEGIN
  SELECT coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'tipo', a.tipo, 'titulo', a.titulo, 'detalle', a.detalle, 'ref', a.ref,
           'de', (SELECT nombre FROM usuarios WHERE id = a.creado_por), 'creado_en', a.creado_en,
           'leido', EXISTS (SELECT 1 FROM avisos_leidos l WHERE l.aviso_id = a.id AND l.usuario_id = p_uid)) ORDER BY a.creado_en DESC), '[]')
    INTO guardados
    FROM (SELECT * FROM avisos a WHERE a.resuelto_en IS NULL AND a.creado_en > now() - interval '30 days'
            AND coalesce(a.creado_por, 0) <> p_uid
            AND (a.para_usuario = p_uid OR a.para_formulario = ANY(p_forms) OR (a.para_auditor AND p_aud))
          ORDER BY a.creado_en DESC LIMIT 60) a;
  IF 'caja' = ANY(p_forms) THEN
    SELECT count(*), sum(t.importe) INTO n, imp FROM cierre_tiradas t JOIN cierres_turno c ON c.id = t.cierre_id
     WHERE t.movimiento_id IS NULL AND c.estado <> 'anulado' AND c.lote_id IS NULL;
    IF n > 0 THEN calc := calc || jsonb_build_object('tipo', 'tiradas', 'titulo', n || ' tirada(s) por recibir en la caja',
      'detalle', 'Total $ ' || num_ar(imp) || '. Están en Caja → Tiradas por recibir.'); END IF;
  END IF;
  IF 'pagos' = ANY(p_forms) THEN
    SELECT count(*), sum(importe) INTO n, imp FROM depositos WHERE sale_de_caja AND estado = 'confirmado' AND controlado_en IS NULL AND lote_id IS NULL;
    IF n > 0 THEN calc := calc || jsonb_build_object('tipo', 'depositos', 'titulo', n || ' depósito(s) de caja sin controlar en el banco',
      'detalle', 'Total $ ' || num_ar(imp) || '. Están en Administración · banco → Depósitos.'); END IF;
  END IF;
  IF 'prestamos' = ANY(p_forms) OR p_aud THEN
    FOR r IN SELECT pm.cheque_vencimiento v, pm.importe, pm.cheque_numero, t.nombre FROM prestamo_movimientos pm
               JOIN prestamos pr ON pr.id = pm.prestamo_id JOIN terceros t ON t.id = pr.tercero_id
              WHERE pm.cheque_estado = 'pendiente' AND pm.anulado_en IS NULL AND pm.cheque_vencimiento <= hoy_ar() + 7
              ORDER BY 1 LIMIT 10 LOOP
      calc := calc || jsonb_build_object('tipo', 'cheque', 'titulo', CASE WHEN r.v < hoy_ar() THEN 'Cheque vencido' ELSE 'Cheque que vence' END ||
        ' el ' || to_char(r.v, 'DD/MM') || ' · ' || r.nombre, 'detalle', '$ ' || num_ar(r.importe) || coalesce(' · N° ' || r.cheque_numero, ''));
    END LOOP;
  END IF;
  RETURN jsonb_build_object('avisos', guardados, 'calculados', calc,
    'sin_leer', (SELECT count(*) FROM jsonb_array_elements(guardados) x WHERE NOT (x->>'leido')::boolean) + jsonb_array_length(calc));
END $f$;

CREATE OR REPLACE FUNCTION avisos_listar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  SELECT * INTO pf FROM perfil_de((yo->>'id')::int, aud);
  RETURN jsonb_build_object('ok', true) || avisos_json((yo->>'id')::int, aud, pf.formularios);
END $f$;

CREATE OR REPLACE FUNCTION aviso_leido(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  INSERT INTO avisos_leidos(aviso_id, usuario_id)
    SELECT x::bigint, (yo->>'id')::int FROM jsonb_array_elements_text(coalesce(p->'ids', '[]')) x
     WHERE EXISTS (SELECT 1 FROM avisos WHERE id = x::bigint)
  ON CONFLICT DO NOTHING;
  RETURN jsonb_build_object('ok', true);
END $f$;

-- auditor: qué formularios y cajas tiene cada usuario
CREATE OR REPLACE FUNCTION perfil_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_forms text[]; v_fuentes int[];
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_gestionar_usuarios')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF NOT EXISTS (SELECT 1 FROM usuarios WHERE id = (p->>'usuario_id')::int) THEN RETURN jsonb_build_object('ok', false, 'error', 'No existe ese usuario'); END IF;
  SELECT array_agg(x) INTO v_forms FROM jsonb_array_elements_text(coalesce(p->'formularios', '[]')) x WHERE x IN (SELECT codigo FROM formularios_carga);
  SELECT array_agg(x::int) INTO v_fuentes FROM jsonb_array_elements_text(coalesce(p->'fuentes', '[]')) x WHERE x::int IN (SELECT id FROM fuentes);
  INSERT INTO perfiles_carga(usuario_id, formularios, fuentes, actualizado_por, actualizado_en)
    VALUES ((p->>'usuario_id')::int, coalesce(v_forms, '{}'), coalesce(v_fuentes, '{}'), (yo->>'id')::int, now())
  ON CONFLICT (usuario_id) DO UPDATE SET formularios = EXCLUDED.formularios, fuentes = EXCLUDED.fuentes,
    actualizado_por = EXCLUDED.actualizado_por, actualizado_en = now();
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES ((yo->>'id')::int, 'perfil_carga', p);
  RETURN jsonb_build_object('ok', true);
END $f$;

CREATE OR REPLACE FUNCTION perfiles_listar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_gestionar_usuarios')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  RETURN jsonb_build_object('ok', true,
    'formularios', (SELECT jsonb_agg(to_jsonb(f) ORDER BY orden) FROM formularios_carga f),
    'fuentes', (SELECT jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre) ORDER BY id) FROM fuentes WHERE activo),
    'perfiles', (SELECT coalesce(jsonb_agg(jsonb_build_object('usuario_id', u.id, 'nombre', u.nombre, 'rol', u.rol,
        'formularios', (perfil_de(u.id, r.puede_ver_auditoria)).formularios, 'fuentes', (perfil_de(u.id, r.puede_ver_auditoria)).fuentes,
        'propio', EXISTS (SELECT 1 FROM perfiles_carga pc WHERE pc.usuario_id = u.id)) ORDER BY u.nombre), '[]')
      FROM usuarios u JOIN roles r ON r.codigo = u.rol WHERE u.activo AND r.puede_cargar));
END $f$;

-- ===================== caja: guardar un movimiento (con todo lo que dispara) =====================
-- p: {fuente_id, concepto_id, fecha, importe, turno, observacion, comprobante, medio_pago,
--     cliente_id, playero_id, tercero_id, prestamo_id, fuente_destino_id, sentido: entra|sale}
CREATE OR REPLACE FUNCTION caja_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; v_uid int; pf record; c conceptos_carga; f fuentes; r jsonb; v_id bigint; m movimientos;
  v_dest fuentes; v_par bigint; v_cli int; v_ter int; v_pre int; v_play int; v_dep bigint; v_nombre text;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int; v_nombre := yo->>'nombre';
  SELECT * INTO pf FROM perfil_de(v_uid, aud);
  IF NOT aud AND NOT ((p->>'fuente_id')::int = ANY(pf.fuentes)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Esa caja no está en tu perfil'); END IF;
  SELECT * INTO c FROM conceptos_carga WHERE id = (p->>'concepto_id')::int;
  SELECT * INTO f FROM fuentes WHERE id = (p->>'fuente_id')::int;
  v_cli := nullif(p->>'cliente_id', '')::int; v_ter := nullif(p->>'tercero_id', '')::int;
  v_pre := nullif(p->>'prestamo_id', '')::int; v_play := nullif(p->>'playero_id', '')::int;
  IF c.pide_cliente AND v_cli IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí el cliente'); END IF;
  IF c.pide_prestamo AND v_pre IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí el préstamo'); END IF;
  IF c.pide_tercero AND v_ter IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí a dónde va el depósito'); END IF;
  IF c.pide_destino THEN
    SELECT * INTO v_dest FROM fuentes WHERE id = nullif(p->>'fuente_destino_id', '')::int AND activo;
    IF NOT FOUND OR v_dest.id = f.id THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí la otra caja del pase'); END IF;
  END IF;
  IF c.pide_sentido AND coalesce(p->>'sentido', '') NOT IN ('entra','sale') THEN RETURN jsonb_build_object('ok', false, 'error', 'Indicá si la plata entra o sale'); END IF;

  -- validaciones comunes, alertas y auditoría: las de siempre
  r := carga_guardar(p_token, p - 'fuente_destino_id');
  IF NOT (r->>'ok')::boolean THEN RETURN r; END IF;
  v_id := (r->>'id')::bigint;

  -- signo: pase y ajuste según el sentido; el resto lo pone el concepto
  UPDATE movimientos SET
      importe = CASE WHEN c.pide_sentido AND p->>'sentido' = 'entra' THEN abs(importe)
                     WHEN c.pide_destino AND p->>'sentido' = 'entra' THEN abs(importe) ELSE importe END,
      cliente_id = v_cli, tercero_id = v_ter, prestamo_id = v_pre, playero_id = v_play, hora = now(),
      concepto = CASE WHEN c.pide_destino THEN coalesce(observacion, 'Pase') || ' → ' || v_dest.nombre ELSE concepto END
   WHERE id = v_id RETURNING * INTO m;

  -- pase entre cajas: la otra punta
  IF c.pide_destino THEN
    INSERT INTO movimientos(fecha, concepto, importe, imputacion, categoria, fuente_id, cargado_por, concepto_id, turno, comprobante,
        observacion, periodo, origen, estado, par_id, hora)
    VALUES (m.fecha, coalesce(m.observacion, 'Pase') || ' ← ' || f.nombre, -m.importe, m.imputacion, m.categoria, v_dest.id, v_uid, m.concepto_id,
        m.turno, m.comprobante, m.observacion, m.periodo, 'carga', m.estado, m.id, now())
    RETURNING id INTO v_par;
    UPDATE movimientos SET par_id = v_par WHERE id = m.id;
    PERFORM aviso_crear(NULL, 'pase', 'Pase de caja: $ ' || num_ar(abs(m.importe)) || CASE WHEN m.importe < 0 THEN ' de ' || f.nombre || ' a ' || v_dest.nombre
        ELSE ' de ' || v_dest.nombre || ' a ' || f.nombre END, 'Lo cargó ' || v_nombre || '. Ya figura en las dos cajas.',
      jsonb_build_object('movimiento_id', m.id), v_uid, false,
      (SELECT pc.usuario_id FROM perfiles_carga pc WHERE v_dest.id = ANY(pc.fuentes) AND pc.usuario_id <> v_uid LIMIT 1));
  END IF;
  -- depósito de efectivo: queda en la lista de depósitos y le avisa a quien controla el banco
  IF c.nombre = 'DEPÓSITO' THEN
    INSERT INTO depositos(fecha, importe, sale_de_caja, fuente_id, tercero_id, comprobante, observacion, movimiento_id, prestamo_id, cargado_por)
      VALUES (m.fecha, abs(m.importe), f.lleva_saldo, f.id, v_ter, m.comprobante, m.observacion, m.id, v_pre, v_uid) RETURNING id INTO v_dep;
    IF f.lleva_saldo THEN
      PERFORM aviso_crear('pagos', 'deposito', 'Depósito de caja: $ ' || num_ar(abs(m.importe)) || ' a ' || coalesce((SELECT nombre FROM terceros WHERE id = v_ter), '—'),
        'Lo cargó ' || v_nombre || ' el ' || to_char(m.fecha, 'DD/MM') || coalesce(' · comprobante ' || m.comprobante, '') || '. Controlalo en el extracto.',
        jsonb_build_object('deposito_id', v_dep), v_uid);
    END IF;
  END IF;
  -- cobranza de un cliente con cuenta corriente: se suma a su cuenta
  IF c.nombre = 'COBRANZA CLIENTE CTA CTE' AND m.importe > 0 THEN
    INSERT INTO cliente_cobranzas(cliente_id, fecha, importe, medio, detalle, cargado_por, movimiento_id)
      VALUES (v_cli, m.fecha, m.importe, CASE WHEN f.lleva_saldo THEN 'Efectivo' ELSE coalesce(m.medio_pago, 'Transferencia') END,
              f.nombre || coalesce(' · ' || m.turno, '') || coalesce(' · ' || m.observacion, ''), v_uid, m.id);
    PERFORM aviso_crear('playa', 'cobranza', 'Cobranza de ' || (SELECT nombre FROM clientes_remito WHERE id = v_cli) || ': $ ' || num_ar(m.importe),
      'En ' || f.nombre || ', cargada por ' || v_nombre || '. Ya está en su cuenta corriente.', jsonb_build_object('cliente_id', v_cli), v_uid);
  END IF;
  -- préstamo: entrega o devolución
  IF c.pide_prestamo THEN
    INSERT INTO prestamo_movimientos(prestamo_id, fecha, tipo, importe, medio, descripcion, movimiento_id, cargado_por)
      VALUES (v_pre, m.fecha, CASE WHEN c.tipo = 'ingreso' THEN 'entrega' ELSE 'devolucion' END, abs(m.importe),
              CASE WHEN f.lleva_saldo THEN 'efectivo' ELSE 'banco' END, m.observacion, m.id, v_uid);
    PERFORM aviso_crear('prestamos', 'prestamo', c.nombre || ': $ ' || num_ar(abs(m.importe)) || ' · ' ||
        (SELECT t.nombre FROM prestamos pr JOIN terceros t ON t.id = pr.tercero_id WHERE pr.id = v_pre),
      'En ' || f.nombre || ', cargado por ' || v_nombre || '. Ya está en el préstamo.', jsonb_build_object('prestamo_id', v_pre), v_uid);
  END IF;
  RETURN r || jsonb_build_object('par_id', v_par, 'deposito_id', v_dep, 'saldo', CASE WHEN f.lleva_saldo THEN caja_saldo_al(f.id, hoy_ar() + 1) END);
END $f$;

-- ===================== caja: libro con saldo, control por turno y tiradas por recibir =====================
CREATE OR REPLACE FUNCTION caja_libro(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record; f fuentes; v_desde date; v_hasta date; v_ini numeric;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  SELECT * INTO pf FROM perfil_de((yo->>'id')::int, aud);
  SELECT * INTO f FROM fuentes WHERE id = (p->>'fuente_id')::int;
  IF NOT FOUND OR NOT (aud OR f.id = ANY(pf.fuentes)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Esa caja no está en tu perfil'); END IF;
  BEGIN v_hasta := coalesce((p->>'hasta')::date, hoy_ar()); v_desde := coalesce((p->>'desde')::date, v_hasta - 6);
  EXCEPTION WHEN others THEN v_hasta := hoy_ar(); v_desde := v_hasta - 6; END;
  IF v_hasta < v_desde OR v_hasta - v_desde > 400 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el período'); END IF;
  v_ini := CASE WHEN f.lleva_saldo THEN caja_saldo_al(f.id, v_desde) END;
  RETURN jsonb_build_object('ok', true, 'fuente', jsonb_build_object('id', f.id, 'nombre', f.nombre, 'lleva_saldo', f.lleva_saldo),
    'desde', v_desde, 'hasta', v_hasta, 'saldo_inicial', v_ini,
    'saldo_actual', CASE WHEN f.lleva_saldo THEN caja_saldo_al(f.id, hoy_ar() + 1) END,
    'movimientos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'fecha', x.fecha, 'concepto', x.concepto, 'imputacion', x.imputacion,
          'tipo', x.tipo, 'importe', x.importe, 'turno', x.turno, 'comprobante', x.comprobante, 'observacion', x.observacion,
          'cliente', x.cliente, 'tercero', x.tercero, 'playero', x.playero, 'estado', x.estado, 'origen', x.origen,
          'autor', autor_json(x.cargado_por, x.lote_id)->>'nombre', 'mio', x.cargado_por = (yo->>'id')::int,
          'puede_anular', x.estado <> 'anulado' AND (aud OR (x.cargado_por = (yo->>'id')::int AND x.origen = 'carga'
               AND x.creado_en > now() - make_interval(hours => coalesce((param('horas_edicion'))::text::int, 24)))),
          'saldo', CASE WHEN f.lleva_saldo THEN v_ini + x.acum END) ORDER BY x.fecha DESC, x.orden DESC), '[]')
      FROM (SELECT m.*, c.tipo, cl.nombre cliente, t.nombre tercero, pl.nombre playero,
                   coalesce(m.hora, m.creado_en) orden,
                   sum(CASE WHEN m.estado <> 'anulado' THEN m.importe ELSE 0 END) OVER (ORDER BY m.fecha, coalesce(m.hora, m.creado_en), m.id) acum
              FROM movimientos m LEFT JOIN conceptos_carga c ON c.id = m.concepto_id
              LEFT JOIN clientes_remito cl ON cl.id = m.cliente_id LEFT JOIN terceros t ON t.id = m.tercero_id
              LEFT JOIN playeros pl ON pl.id = m.playero_id
             WHERE m.fuente_id = f.id AND m.fecha BETWEEN v_desde AND v_hasta) x),
    -- por día: entradas, salidas y saldo al cierre del día
    'dias', (SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', d.fecha, 'entradas', d.ent, 'salidas', d.sal,
          'saldo', CASE WHEN f.lleva_saldo THEN v_ini + d.acum END) ORDER BY d.fecha DESC), '[]')
      FROM (SELECT fecha, ent, sal, sum(ent + sal) OVER (ORDER BY fecha) acum
              FROM (SELECT fecha, sum(greatest(importe, 0)) ent, sum(least(importe, 0)) sal FROM movimientos
                     WHERE fuente_id = f.id AND estado <> 'anulado' AND fecha BETWEEN v_desde AND v_hasta GROUP BY fecha) d0) d),
    -- control por turno: lo que entró a la caja contra lo que dice el cierre de turno (efectivo declarado)
    'turnos', CASE WHEN f.lleva_saldo THEN (SELECT coalesce(jsonb_agg(jsonb_build_object('fecha', t.fecha, 'turno', t.turno,
          'en_caja', t.en_caja, 'efectivo_turno', t.efectivo, 'tiradas', t.tiradas, 'responsable', t.responsable,
          'diferencia', CASE WHEN t.efectivo IS NOT NULL THEN coalesce(t.en_caja, 0) - t.efectivo END) ORDER BY t.fecha DESC, t.n DESC), '[]')
      FROM (SELECT coalesce(a.fecha, b.fecha) fecha, coalesce(b.turno, 'Turno ' || a.n) turno, coalesce(a.n, b.n) n, a.en_caja, b.efectivo, b.tiradas, b.responsable
              FROM (SELECT m.fecha, turno_n(coalesce(m.turno, m.imputacion)) n, sum(m.importe) en_caja FROM movimientos m
                     WHERE m.fuente_id = f.id AND m.estado <> 'anulado' AND m.fecha BETWEEN v_desde AND v_hasta
                       AND (m.imputacion LIKE 'VENTAS TURNO %' OR (m.turno IS NOT NULL AND m.imputacion IN ('COBRANZA CLIENTE CTA CTE','AJUSTE DE CAJA')))
                     GROUP BY 1, 2) a
              FULL JOIN (SELECT c.fecha, turno_n(c.turno) n, c.turno, c.responsable, c.efectivo_declarado efectivo,
                                (SELECT sum(importe) FROM cierre_tiradas WHERE cierre_id = c.id) tiradas
                           FROM cierres_turno c WHERE c.estado <> 'anulado' AND c.fecha BETWEEN v_desde AND v_hasta) b
                ON a.fecha = b.fecha AND a.n = b.n) t) END,
    'tiradas_por_recibir', CASE WHEN f.lleva_saldo AND f.centro = 'Playa' THEN (SELECT coalesce(jsonb_agg(jsonb_build_object('id', t.id,
          'fecha', c.fecha, 'turno', c.turno, 'comprobante', t.comprobante, 'empleado', coalesce(pl.nombre, t.empleado), 'importe', t.importe,
          'cierre', c.numero_cierre) ORDER BY c.fecha, c.turno, t.numero), '[]')
      FROM cierre_tiradas t JOIN cierres_turno c ON c.id = t.cierre_id LEFT JOIN playeros pl ON pl.id = t.playero_id
     WHERE t.movimiento_id IS NULL AND c.estado <> 'anulado' AND c.lote_id IS NULL) END,
    'ultimo_arqueo', (SELECT to_jsonb(a) - 'billetes' || jsonb_build_object('billetes', a.billetes) FROM caja_arqueos a WHERE a.fuente_id = f.id ORDER BY a.fecha DESC, a.id DESC LIMIT 1));
END $f$;

-- caja: recibir tiradas del cierre (crea el ingreso de cada una)
CREATE OR REPLACE FUNCTION tiradas_recibir(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record; v_uid int; f fuentes; t record; v_id bigint; n int := 0; imp numeric := 0; c conceptos_carga;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int;
  SELECT * INTO pf FROM perfil_de(v_uid, aud);
  SELECT * INTO f FROM fuentes WHERE id = (p->>'fuente_id')::int;
  IF NOT FOUND OR NOT f.lleva_saldo OR NOT (aud OR f.id = ANY(pf.fuentes)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí tu caja'); END IF;
  FOR t IN SELECT ti.*, ct.fecha, ct.turno FROM cierre_tiradas ti JOIN cierres_turno ct ON ct.id = ti.cierre_id
            WHERE ti.id IN (SELECT x::bigint FROM jsonb_array_elements_text(coalesce(p->'ids', '[]')) x)
              AND ti.movimiento_id IS NULL AND ct.estado <> 'anulado' FOR UPDATE OF ti LOOP
    SELECT * INTO c FROM conceptos_carga WHERE nombre = 'VENTAS TURNO ' || coalesce(turno_n(t.turno), 1);
    INSERT INTO movimientos(fecha, concepto, importe, imputacion, categoria, fuente_id, cargado_por, concepto_id, medio_pago, turno,
        comprobante, observacion, periodo, origen, estado, playero_id, cierre_id, hora)
      VALUES (t.fecha, 'Tirada ' || t.comprobante || coalesce(' · ' || t.empleado, ''), t.importe, c.nombre, c.categoria, f.id, v_uid, c.id,
        'Efectivo', t.turno, t.comprobante, NULL, date_trunc('month', t.fecha)::date, 'carga', 'aprobado', t.playero_id, t.cierre_id, now())
      RETURNING id INTO v_id;
    UPDATE cierre_tiradas SET movimiento_id = v_id WHERE id = t.id;
    n := n + 1; imp := imp + t.importe;
  END LOOP;
  IF n = 0 THEN RETURN jsonb_build_object('ok', false, 'error', 'No hay tiradas para recibir (ya se recibieron o el cierre se anuló)'); END IF;
  INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (v_uid, 'tiradas_recibir', jsonb_build_object('n', n, 'importe', imp, 'fuente', f.id));
  RETURN jsonb_build_object('ok', true, 'recibidas', n, 'importe', imp, 'saldo', caja_saldo_al(f.id, hoy_ar() + 1));
END $f$;

-- caja: arqueo (conteo de billetes contra el saldo)
CREATE OR REPLACE FUNCTION arqueo_guardar(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record; v_uid int; f fuentes; v_fecha date; v_tot numeric; v_otros numeric; v_saldo numeric; v_dif numeric;
  v_bill jsonb; v_id bigint; v_tol numeric;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int;
  SELECT * INTO pf FROM perfil_de(v_uid, aud);
  SELECT * INTO f FROM fuentes WHERE id = (p->>'fuente_id')::int;
  IF NOT FOUND OR NOT f.lleva_saldo OR NOT (aud OR f.id = ANY(pf.fuentes)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí tu caja'); END IF;
  BEGIN v_fecha := coalesce((p->>'fecha')::date, hoy_ar()); EXCEPTION WHEN others THEN v_fecha := NULL; END;
  IF v_fecha IS NULL OR v_fecha > hoy_ar() THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá la fecha'); END IF;
  SELECT coalesce(jsonb_object_agg(k, (v #>> '{}')::int), '{}'), coalesce(sum(k::numeric * (v #>> '{}')::int), 0) INTO v_bill, v_tot
    FROM jsonb_each(coalesce(p->'billetes', '{}')) e(k, v) WHERE k ~ '^\d+$' AND (v #>> '{}') ~ '^\d+$' AND (v #>> '{}')::int > 0;
  v_otros := coalesce(ia_num(p->'otros'), 0);
  v_tot := v_tot + v_otros;
  IF v_tot <= 0 THEN RETURN jsonb_build_object('ok', false, 'error', 'Cargá la cantidad de billetes'); END IF;
  v_saldo := caja_saldo_al(f.id, v_fecha + 1);
  v_dif := v_tot - v_saldo;
  INSERT INTO caja_arqueos(fuente_id, fecha, billetes, otros, total, saldo_sistema, diferencia, observacion, cargado_por)
    VALUES (f.id, v_fecha, v_bill, v_otros, v_tot, v_saldo, v_dif, nullif(left(trim(p->>'observacion'), 300), ''), v_uid) RETURNING id INTO v_id;
  v_tol := coalesce((param('tolerancia_caja'))::text::numeric, 500);
  IF abs(v_dif) > v_tol THEN
    PERFORM aviso_crear('pagos', 'arqueo', 'Arqueo de ' || f.nombre || ' con diferencia de $ ' || num_ar(v_dif),
      'Contado $ ' || num_ar(v_tot) || ' contra $ ' || num_ar(v_saldo) || ' del sistema (' || to_char(v_fecha, 'DD/MM') || ', ' || (yo->>'nombre') || ').',
      jsonb_build_object('arqueo_id', v_id), v_uid, true);
  END IF;
  RETURN jsonb_build_object('ok', true, 'id', v_id, 'total', v_tot, 'saldo_sistema', v_saldo, 'diferencia', v_dif, 'tolerancia', v_tol);
END $f$;

-- ===================== administración: depósitos =====================
-- listado + controlar (los de caja) + alta de un pago desde el banco. p: {desde, hasta} | {controlar: [ids]} | {alta: {fecha, importe, tercero_id, comprobante, observacion, prestamo_id}}
CREATE OR REPLACE FUNCTION depositos_gestion(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record; v_uid int; v_desde date; v_hasta date; v_fecha date; v_imp numeric; v_id bigint; n int;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int;
  SELECT * INTO pf FROM perfil_de(v_uid, aud);
  IF NOT (aud OR 'pagos' = ANY(pf.formularios) OR 'caja' = ANY(pf.formularios)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF p ? 'controlar' THEN
    IF NOT (aud OR 'pagos' = ANY(pf.formularios)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
    UPDATE depositos SET controlado_por = v_uid, controlado_en = now()
     WHERE id IN (SELECT x::bigint FROM jsonb_array_elements_text(p->'controlar') x) AND controlado_en IS NULL;
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN jsonb_build_object('ok', true, 'controlados', n);
  END IF;
  IF p ? 'alta' THEN
    IF NOT (aud OR 'pagos' = ANY(pf.formularios)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
    BEGIN v_fecha := (p#>>'{alta,fecha}')::date; EXCEPTION WHEN others THEN v_fecha := NULL; END;
    v_imp := ia_num(p#>'{alta,importe}');
    IF v_fecha IS NULL OR v_fecha > hoy_ar() THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá la fecha'); END IF;
    IF v_imp IS NULL OR v_imp <= 0 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá el importe'); END IF;
    IF NOT EXISTS (SELECT 1 FROM terceros WHERE id = (p#>>'{alta,tercero_id}')::int) THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí a quién se depositó'); END IF;
    INSERT INTO depositos(fecha, importe, sale_de_caja, tercero_id, comprobante, observacion, prestamo_id, cargado_por, controlado_por, controlado_en)
      VALUES (v_fecha, v_imp, false, (p#>>'{alta,tercero_id}')::int, nullif(left(trim(p#>>'{alta,comprobante}'), 60), ''),
              nullif(left(trim(p#>>'{alta,observacion}'), 300), ''), nullif(p#>>'{alta,prestamo_id}', '')::int, v_uid, v_uid, now())
      RETURNING id INTO v_id;
    IF nullif(p#>>'{alta,prestamo_id}', '') IS NOT NULL THEN
      INSERT INTO prestamo_movimientos(prestamo_id, fecha, tipo, importe, medio, descripcion, deposito_id, cargado_por)
        VALUES ((p#>>'{alta,prestamo_id}')::int, v_fecha, 'devolucion', v_imp, 'depósito', nullif(trim(p#>>'{alta,observacion}'), ''), v_id, v_uid);
    END IF;
    INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (v_uid, 'deposito_banco', p->'alta' || jsonb_build_object('id', v_id));
    RETURN jsonb_build_object('ok', true, 'id', v_id);
  END IF;
  BEGIN v_hasta := coalesce((p->>'hasta')::date, hoy_ar()); v_desde := coalesce((p->>'desde')::date, date_trunc('month', v_hasta)::date);
  EXCEPTION WHEN others THEN v_hasta := hoy_ar(); v_desde := date_trunc('month', v_hasta)::date; END;
  RETURN jsonb_build_object('ok', true, 'desde', v_desde, 'hasta', v_hasta,
    'depositos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'fecha', d.fecha, 'importe', d.importe, 'sale_de_caja', d.sale_de_caja,
        'caja', f.nombre, 'destino', coalesce(t.nombre, d.destino_texto), 'comprobante', d.comprobante, 'observacion', d.observacion,
        'controlado', d.controlado_en IS NOT NULL OR d.lote_id IS NOT NULL, 'autor', autor_json(d.cargado_por, d.lote_id)->>'nombre') ORDER BY d.fecha DESC, d.id DESC), '[]')
      FROM depositos d LEFT JOIN fuentes f ON f.id = d.fuente_id LEFT JOIN terceros t ON t.id = d.tercero_id
     WHERE d.estado = 'confirmado' AND d.fecha BETWEEN v_desde AND v_hasta),
    'por_destino', (SELECT coalesce(jsonb_agg(jsonb_build_object('destino', x.destino, 'de_caja', x.caja, 'desde_banco', x.banco) ORDER BY x.caja + x.banco DESC), '[]')
      FROM (SELECT coalesce(t.nombre, 'Sin identificar') destino, sum(CASE WHEN d.sale_de_caja THEN d.importe ELSE 0 END) caja,
                   sum(CASE WHEN NOT d.sale_de_caja THEN d.importe ELSE 0 END) banco
              FROM depositos d LEFT JOIN terceros t ON t.id = d.tercero_id
             WHERE d.estado = 'confirmado' AND d.fecha BETWEEN v_desde AND v_hasta GROUP BY 1) x));
END $f$;

-- ===================== préstamos =====================
-- p: {} listado | {alta: {tercero_id, sentido, moneda, fecha, descripcion}} | {mov: {prestamo_id, fecha, tipo, importe, medio, cheque_numero, cheque_vencimiento, descripcion}}
--    | {cheque: {id, estado}} | {cancelar: id}
CREATE OR REPLACE FUNCTION prestamos_gestion(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record; v_uid int; v_id bigint; v_fecha date; v_imp numeric; v_venc date;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int;
  SELECT * INTO pf FROM perfil_de(v_uid, aud);
  IF NOT (aud OR 'prestamos' = ANY(pf.formularios)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  IF p ? 'alta' THEN
    BEGIN v_fecha := (p#>>'{alta,fecha}')::date; EXCEPTION WHEN others THEN v_fecha := NULL; END;
    IF v_fecha IS NULL OR NOT EXISTS (SELECT 1 FROM terceros WHERE id = (p#>>'{alta,tercero_id}')::int)
       OR nullif(trim(p#>>'{alta,descripcion}'), '') IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Completá quién, la fecha y una descripción'); END IF;
    INSERT INTO prestamos(tercero_id, sentido, moneda, fecha, descripcion, cargado_por)
      VALUES ((p#>>'{alta,tercero_id}')::int, coalesce(nullif(p#>>'{alta,sentido}', ''), 'recibido'), coalesce(nullif(p#>>'{alta,moneda}', ''), 'ARS'),
              v_fecha, left(trim(p#>>'{alta,descripcion}'), 200), v_uid) RETURNING id INTO v_id;
    INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (v_uid, 'prestamo_alta', p->'alta' || jsonb_build_object('id', v_id));
    RETURN jsonb_build_object('ok', true, 'id', v_id);
  ELSIF p ? 'mov' THEN
    BEGIN v_fecha := (p#>>'{mov,fecha}')::date; v_venc := nullif(p#>>'{mov,cheque_vencimiento}', '')::date;
    EXCEPTION WHEN others THEN v_fecha := NULL; END;
    v_imp := ia_num(p#>'{mov,importe}');
    IF v_fecha IS NULL OR v_imp IS NULL OR v_imp <= 0 OR coalesce(p#>>'{mov,tipo}', '') NOT IN ('entrega','devolucion','compensacion','interes') THEN
      RETURN jsonb_build_object('ok', false, 'error', 'Revisá la fecha, el tipo y el importe'); END IF;
    IF NOT EXISTS (SELECT 1 FROM prestamos WHERE id = (p#>>'{mov,prestamo_id}')::int) THEN RETURN jsonb_build_object('ok', false, 'error', 'Elegí el préstamo'); END IF;
    INSERT INTO prestamo_movimientos(prestamo_id, fecha, tipo, importe, medio, cheque_numero, cheque_vencimiento, cheque_estado, descripcion, cargado_por)
      VALUES ((p#>>'{mov,prestamo_id}')::int, v_fecha, p#>>'{mov,tipo}', v_imp, nullif(left(p#>>'{mov,medio}', 40), ''),
              nullif(left(trim(p#>>'{mov,cheque_numero}'), 40), ''), v_venc, CASE WHEN v_venc IS NOT NULL THEN 'pendiente' END,
              nullif(left(trim(p#>>'{mov,descripcion}'), 300), ''), v_uid) RETURNING id INTO v_id;
    INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (v_uid, 'prestamo_mov', p->'mov' || jsonb_build_object('id', v_id));
    RETURN jsonb_build_object('ok', true, 'id', v_id);
  ELSIF p ? 'cheque' THEN
    UPDATE prestamo_movimientos SET cheque_estado = p#>>'{cheque,estado}'
     WHERE id = (p#>>'{cheque,id}')::bigint AND cheque_estado IS NOT NULL AND p#>>'{cheque,estado}' IN ('pendiente','pagado','compensado');
    RETURN jsonb_build_object('ok', FOUND);
  ELSIF p ? 'cancelar' THEN
    UPDATE prestamos SET estado = CASE WHEN estado = 'vigente' THEN 'cancelado' ELSE 'vigente' END WHERE id = (p->>'cancelar')::int;
    RETURN jsonb_build_object('ok', FOUND);
  END IF;
  RETURN jsonb_build_object('ok', true, 'hoy', hoy_ar(),
    'prestamos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'tercero', t.nombre, 'sentido', pr.sentido, 'moneda', pr.moneda,
        'fecha', pr.fecha, 'descripcion', pr.descripcion, 'estado', pr.estado, 'autor', autor_json(pr.cargado_por, pr.lote_id)->>'nombre',
        'entregado', s.ent, 'devuelto', s.dev, 'saldo', s.ent - s.dev,
        'cheques_pendientes', (SELECT count(*) FROM prestamo_movimientos x WHERE x.prestamo_id = pr.id AND x.cheque_estado = 'pendiente' AND x.anulado_en IS NULL),
        'movimientos', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'fecha', x.fecha, 'tipo', x.tipo, 'importe', x.importe, 'medio', x.medio,
              'cheque_numero', x.cheque_numero, 'cheque_vencimiento', x.cheque_vencimiento, 'cheque_estado', x.cheque_estado,
              'descripcion', x.descripcion, 'autor', autor_json(x.cargado_por, x.lote_id)->>'nombre') ORDER BY x.fecha, x.id), '[]')
            FROM prestamo_movimientos x WHERE x.prestamo_id = pr.id AND x.anulado_en IS NULL))
        ORDER BY pr.estado DESC, t.nombre, pr.fecha), '[]')
      FROM prestamos pr JOIN terceros t ON t.id = pr.tercero_id
      CROSS JOIN LATERAL (SELECT coalesce(sum(CASE WHEN tipo IN ('entrega','interes') THEN importe WHEN tipo = 'ajuste' THEN importe ELSE 0 END), 0) ent,
                                 coalesce(sum(CASE WHEN tipo IN ('devolucion','compensacion') THEN importe ELSE 0 END), 0) dev
                            FROM prestamo_movimientos WHERE prestamo_id = pr.id AND anulado_en IS NULL) s),
    'cheques', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'tercero', t.nombre, 'importe', x.importe, 'numero', x.cheque_numero,
        'vencimiento', x.cheque_vencimiento, 'descripcion', x.descripcion) ORDER BY x.cheque_vencimiento), '[]')
      FROM prestamo_movimientos x JOIN prestamos pr ON pr.id = x.prestamo_id JOIN terceros t ON t.id = pr.tercero_id
     WHERE x.cheque_estado = 'pendiente' AND x.anulado_en IS NULL));
END $f$;

-- ===================== precios =====================
-- p: {} últimos precios e historia | {fecha, turno, precios: [{producto_id, precio}]}
CREATE OR REPLACE FUNCTION precios_gestion(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record; v_uid int; v_fecha date; n int := 0; x jsonb;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean; v_uid := (yo->>'id')::int;
  SELECT * INTO pf FROM perfil_de(v_uid, aud);
  IF p ? 'precios' THEN
    IF NOT (aud OR 'precios' = ANY(pf.formularios)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
    BEGIN v_fecha := (p->>'fecha')::date; EXCEPTION WHEN others THEN v_fecha := NULL; END;
    IF v_fecha IS NULL OR v_fecha > hoy_ar() + 1 THEN RETURN jsonb_build_object('ok', false, 'error', 'Revisá la fecha'); END IF;
    FOR x IN SELECT * FROM jsonb_array_elements(p->'precios') LOOP
      IF ia_num(x->'precio') > 0 AND EXISTS (SELECT 1 FROM productos_combustible WHERE id = (x->>'producto_id')::int) THEN
        INSERT INTO precios_combustible(producto_id, desde, turno, precio, cargado_por)
          VALUES ((x->>'producto_id')::int, v_fecha, nullif(p->>'turno', ''), ia_num(x->'precio'), v_uid)
        ON CONFLICT (producto_id, desde, coalesce(turno, '')) DO UPDATE SET precio = EXCLUDED.precio, cargado_por = EXCLUDED.cargado_por, lote_id = NULL, creado_en = now();
        n := n + 1;
      END IF;
    END LOOP;
    IF n = 0 THEN RETURN jsonb_build_object('ok', false, 'error', 'Cargá al menos un precio'); END IF;
    PERFORM aviso_crear('caja', 'precio', 'Cambio de precio desde el ' || to_char(v_fecha, 'DD/MM') || coalesce(' ' || nullif(p->>'turno', ''), ''),
      (SELECT string_agg(pc.nombre || ' $ ' || num_ar(ia_num(x2->'precio')), ' · ') FROM jsonb_array_elements(p->'precios') x2
         JOIN productos_combustible pc ON pc.id = (x2->>'producto_id')::int WHERE ia_num(x2->'precio') > 0), NULL, v_uid);
    RETURN jsonb_build_object('ok', true, 'guardados', n);
  END IF;
  RETURN jsonb_build_object('ok', true,
    'historia', (SELECT coalesce(jsonb_agg(jsonb_build_object('desde', h.desde, 'turno', h.turno, 'precios', h.pr) ORDER BY h.desde DESC, h.turno DESC), '[]')
      FROM (SELECT desde, coalesce(turno, '') turno, jsonb_object_agg(producto_id::text, precio) pr FROM precios_combustible
             WHERE desde >= hoy_ar() - 400 GROUP BY 1, 2 ORDER BY 1 DESC LIMIT 120) h),
    'productos', (SELECT jsonb_agg(jsonb_build_object('id', id, 'nombre', nombre) ORDER BY orden) FROM productos_combustible WHERE activo));
END $f$;

-- ===================== permisos =====================
REVOKE EXECUTE ON FUNCTION perfil_de(int, boolean), aviso_crear(text, text, text, text, jsonb, int, boolean, int), avisos_json(int, boolean, text[]),
  caja_saldo_al(int, date), turno_n(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION perfil_carga(text, jsonb), avisos_listar(text, jsonb), aviso_leido(text, jsonb), perfil_guardar(text, jsonb),
  perfiles_listar(text, jsonb), caja_guardar(text, jsonb), caja_libro(text, jsonb), tiradas_recibir(text, jsonb), arqueo_guardar(text, jsonb),
  depositos_gestion(text, jsonb), prestamos_gestion(text, jsonb), precios_gestion(text, jsonb), usuario_crear(text, jsonb) TO portal_api;

COMMIT;
