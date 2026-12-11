-- 11 · Lo importado no se muestra a nombre de una persona.
-- Las fuentes de la migración se llamaban por quien llevaba cada planilla
-- ("Caja Base Emi", "Base VIVI", "ENZO"). Hoy todo eso es importado, así que el
-- tablero muestra un nombre neutro con "Importado". Cuando un usuario cargue
-- un movimiento propio, se ve el nombre real de la caja y su autor.

ALTER TABLE fuentes ADD COLUMN IF NOT EXISTS nombre_importado text;
UPDATE fuentes SET nombre_importado = CASE id
  WHEN 1 THEN 'Caja Playa 1'
  WHEN 2 THEN 'Caja Refishop'
  WHEN 3 THEN 'Caja Playa 2'
  WHEN 4 THEN 'Extracto bancario' END
WHERE nombre_importado IS NULL;

-- nombres de la planilla de cobertura (todos vienen de la migración)
CREATE OR REPLACE FUNCTION fuente_importada(p text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p
    WHEN 'Base Emi'      THEN 'Importado · Caja Playa 1'
    WHEN 'Base VIVI'     THEN 'Importado · Caja Playa 2'
    WHEN 'Base Refishop' THEN 'Importado · Caja Refishop'
    WHEN 'ENZO'          THEN 'Importado · Planilla adicional'
    ELSE p END
$$;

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
              (SELECT mes, jsonb_object_agg(fuente_importada(fuente), valor) v FROM cobertura_fuentes WHERE anio = p_anio GROUP BY mes) x),
    'mov', (SELECT coalesce(jsonb_agg(jsonb_build_object('d', to_char(m.fecha,'DD/MM'), 'c', m.concepto, 'i', m.importe,
              'imp', m.imputacion, 'cat', m.categoria,
              -- importado: nombre neutro; cargado por un usuario: nombre real de la caja
              'src', CASE WHEN m.cargado_por IS NULL
                          THEN 'Importado · ' || coalesce(f.nombre_importado, f.nombre, 'sin fuente')
                          ELSE f.nombre END,
              'e', m.estado,
              'a', autor_json(m.cargado_por, m.lote_id)->>'nombre') ORDER BY m.id), '[]')
            FROM movimientos m LEFT JOIN fuentes f ON f.id = m.fuente_id
            WHERE extract(year FROM m.fecha) = p_anio AND extract(month FROM m.fecha) = p_mes AND m.estado <> 'anulado'),
    'autoria', autoria_mes(p_anio, p_mes),
    'informe', (SELECT informe_json(i) FROM informes_mensuales i
                WHERE i.estado = 'publicado' AND (i.anio, i.mes) <= (p_anio, p_mes)
                ORDER BY i.anio DESC, i.mes DESC, i.actualizado_en DESC LIMIT 1)
  );
$function$;

-- el detalle del lote de migración tampoco nombra personas
UPDATE lotes_carga SET fuente_original =
  'Planillas de cajas importadas (Caja Playa 1, Caja Playa 2, Caja Refishop), extracto bancario y tablero Power BI de MVM Consultora'
WHERE id = 1;
