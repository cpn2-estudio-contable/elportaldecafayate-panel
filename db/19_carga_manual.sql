-- 19 · Carga manual del cierre de turno (sin PDF), para cuando no está el PDF de Z-System o la IA no lo puede leer.
-- No cambia cierre_confirmar: se abre una "lectura" vacía marcada como manual y el operario completa el mismo formulario.
-- El cierre queda con carga_manual = true para que el auditor sepa que no salió de un PDF.
-- Los movimientos del banco cargados a mano van por banco_movs_guardar (archivo = 'Carga manual'), sin cambios en la base.
-- Correr como portal_owner después de 18_ver_como.sql (se puede volver a correr).
BEGIN;

ALTER TABLE cierres_turno ADD COLUMN IF NOT EXISTS carga_manual boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION cierre_marcar_manual() RETURNS trigger
LANGUAGE plpgsql AS $f$
BEGIN
  NEW.carga_manual := coalesce(NEW.archivo_hash, '') LIKE 'manual:%';
  RETURN NEW;
END $f$;
DROP TRIGGER IF EXISTS cierre_marcar_manual ON cierres_turno;
CREATE TRIGGER cierre_marcar_manual BEFORE INSERT ON cierres_turno FOR EACH ROW EXECUTE FUNCTION cierre_marcar_manual();

-- p: {} → {ok, lectura_id}. Mismo permiso que subir el PDF: perfil con 'cierre' (o auditor).
CREATE OR REPLACE FUNCTION cierre_manual_iniciar(p_token text, p jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; aud boolean; pf record; v_id bigint;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  aud := (yo->>'puede_ver_auditoria')::boolean;
  SELECT * INTO pf FROM perfil_de((yo->>'id')::int, aud);
  IF NOT (aud OR 'cierre' = ANY(pf.formularios)) THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  INSERT INTO ia_lecturas(tipo, archivo_nombre, archivo_hash, valido, motivo, resultado, usuario_id)
    VALUES ('cierre_pdf', 'Carga manual (sin PDF)', 'manual:' || md5(random()::text || clock_timestamp()::text), true, 'carga manual', NULL, (yo->>'id')::int)
    RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok', true, 'lectura_id', v_id);
END $f$;

REVOKE ALL ON FUNCTION cierre_manual_iniciar(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cierre_manual_iniciar(text, jsonb) TO portal_api;

COMMIT;
