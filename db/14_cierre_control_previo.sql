-- 14 · Carga con IA: control de duplicados apenas la IA lee el PDF del cierre (antes de que el operario lo revise).
-- Sólo agrega una función (no toca tablas). Idempotente: se puede correr más de una vez.
-- Los mismos controles siguen en cierre_confirmar (13_cierre_zsystem.sql), que es el que bloquea al confirmar;
-- éste avisa antes, para que el operario no pierda tiempo revisando un cierre que ya está cargado.
BEGIN;

-- p: {numero_cierre, centro_costo, fecha 'YYYY-MM-DD', turno, tiradas:[comprobante], remitos:[comprobante]}
-- Devuelve {ok, duplicado: bool, avisos: [texto]}. duplicado=true cuando el cierre (por número o por fecha y turno) ya está cargado.
CREATE OR REPLACE FUNCTION cierre_control_previo(p_token text, p jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $f$
DECLARE yo jsonb; v_num text := nullif(left(trim(p->>'numero_cierre'), 40), ''); v_cc text := nullif(left(trim(p->>'centro_costo'), 60), '');
  v_fecha date; v_turno text := nullif(p->>'turno', ''); avisos jsonb := '[]'; dup boolean := false; c record; t text; v_ult text;
BEGIN
  yo := sesion_ok(p_token);
  IF yo IS NULL OR NOT (yo->>'puede_cargar')::boolean THEN RETURN jsonb_build_object('ok', false, 'error', 'Sin permiso'); END IF;
  BEGIN v_fecha := (p->>'fecha')::date; EXCEPTION WHEN others THEN v_fecha := NULL; END;

  IF v_num IS NOT NULL THEN
    SELECT ct.fecha, ct.turno, u.nombre INTO c FROM cierres_turno ct JOIN usuarios u ON u.id = ct.cargado_por
      WHERE ct.sistema = 'zsystem' AND coalesce(ct.centro_costo, '') = coalesce(v_cc, '') AND ct.numero_cierre = v_num
        AND ct.estado <> 'anulado' LIMIT 1;
    IF FOUND THEN
      dup := true;
      avisos := avisos || to_jsonb('El cierre N° ' || v_num || ' ya está cargado (' || to_char(c.fecha, 'DD/MM') || ' · ' || c.turno ||
        ', por ' || c.nombre || '). Este PDF es una reimpresión: no hace falta cargarlo de nuevo.');
    END IF;
  END IF;

  IF NOT dup AND v_fecha IS NOT NULL AND v_turno IS NOT NULL THEN
    SELECT ct.numero_cierre, u.nombre INTO c FROM cierres_turno ct JOIN usuarios u ON u.id = ct.cargado_por
      WHERE ct.fecha = v_fecha AND ct.turno = v_turno AND ct.estado <> 'anulado' LIMIT 1;
    IF FOUND THEN
      dup := true;
      avisos := avisos || to_jsonb('Ya hay un cierre cargado para ' || to_char(v_fecha, 'DD/MM') || ' · ' || v_turno ||
        coalesce(' (N° ' || c.numero_cierre || ')', '') || ', por ' || c.nombre || '. Revisá la fecha y el turno; si el cargado está mal, anulalo primero.');
    END IF;
  END IF;

  -- tiradas y remitos que ya figuran en otro cierre (si el cierre entero ya está cargado, no hace falta listarlos)
  IF NOT dup THEN
  FOR t IN SELECT DISTINCT trim(x) FROM jsonb_array_elements_text(coalesce(p->'tiradas', '[]')) x WHERE trim(x) <> '' ORDER BY 1 LOOP
    IF EXISTS (SELECT 1 FROM cierre_tiradas ti JOIN cierres_turno ct ON ct.id = ti.cierre_id
                 WHERE ti.comprobante = t AND ct.estado <> 'anulado') THEN
      avisos := avisos || to_jsonb('La tirada ' || t || ' ya figura en otro cierre cargado.'); END IF;
  END LOOP;
  FOR t IN SELECT DISTINCT trim(x) FROM jsonb_array_elements_text(coalesce(p->'remitos', '[]')) x WHERE trim(x) <> '' ORDER BY 1 LOOP
    IF EXISTS (SELECT 1 FROM cierre_remitos re JOIN cierres_turno ct ON ct.id = re.cierre_id
                 WHERE re.comprobante = t AND ct.estado <> 'anulado') THEN
      avisos := avisos || to_jsonb('El remito ' || t || ' ya figura en otro cierre cargado.'); END IF;
  END LOOP;
  END IF;

  -- numeración: ¿falta cargar algún cierre entre el último cargado y éste?
  IF NOT dup AND v_num ~ '^\d+$' THEN
    SELECT max(numero_cierre::bigint)::text INTO v_ult FROM cierres_turno
      WHERE sistema = 'zsystem' AND coalesce(centro_costo, '') = coalesce(v_cc, '') AND estado <> 'anulado'
        AND numero_cierre ~ '^\d+$' AND numero_cierre::bigint < v_num::bigint;
    IF v_ult IS NOT NULL AND v_num::bigint - v_ult::bigint > 1 THEN
      avisos := avisos || to_jsonb('El último cierre cargado es el N° ' || v_ult || ': faltan ' || (v_num::bigint - v_ult::bigint - 1) ||
        ' cierre(s) entre ése y éste.'); END IF;
  END IF;

  RETURN jsonb_build_object('ok', true, 'duplicado', dup, 'avisos', avisos);
END $f$;

REVOKE ALL ON FUNCTION cierre_control_previo(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION cierre_control_previo(text, jsonb) TO portal_api;

COMMIT;
