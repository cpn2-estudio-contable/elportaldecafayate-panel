#!/usr/bin/env python3
"""Importa el tablero Power BI publicado de MVM Consultora a Neon (lote 3, ver db/09_mvm_powerbi.sql).

Uso:  DATABASE_URL=<cadena de Neon> PBI_RESOURCE_KEY=<clave k del link del tablero> python3 tools/powerbi_mvm.py [--solo-leer]

Lee el modelo del tablero publicado (link "view?r=..." del Informe Ejecutivo) con la API pública de Power BI
y reemplaza en una sola transacción todo lo del lote 3: mvm_movimientos, dolar_mep, ipm_mensual, mvm_ventas_m3,
mvm_resultados y mvm_cf_tablero. Lo que haya cargado un usuario (cargado_por) no se toca.
Necesita salida a app.powerbi.com, al clúster de datos del tablero y al host HTTP de Neon. Sin dependencias.
"""
import datetime as dt
import gzip
import json
import os
import sys
import urllib.request
from collections import defaultdict

RESOURCE_KEY = os.environ.get('PBI_RESOURCE_KEY', '')       # campo "k" del link del tablero (no va en el repo)
CLUSTER = 'https://wabi-south-central-us-c-primary-api.analysis.windows.net'
LOTE = 3

# medidas del modelo que se guardan por mes (BASE CONSOLIDADA)
MEDIDAS = [
    'Suma_m3', 'VENTAS', 'Ingresos', 'costos_variables', 'costos_fijos', 'utilidad bruta', 'margen_bruto', 'Impuestos',
    'beneficio_antes_impuestos', 'rentabilidad_antes_impuestos', 'beneficio_despues_impuestos', 'rentabilidad_despues_impuestos',
    'punto_equilibrio_m3', 'punto_equilibrio_pesos', 'pv', 'cv', 'pv_dolar', 'cv_dolar',
    'punto_equilibrio_anual_m3_dolar', 'punto_equilibrio_anual_dolar', 'peso_costos_fijos', 'peso_costos_variables', 'precio_por_m3_corriente',
    'Ingresos_dolar', 'ventas_dolar', 'costos_variables_dolar', 'costos_fijos_dolar', 'Impuestos_dolar', 'utilidad bruta dolar',
    'margen_bruto_dolar', 'beneficio_antes_impuestos_dolar', 'rentabilidad_antes_impuestos_dolar',
    'beneficio_despues_impuestos_dolar', 'rentabilidad_despues_impuestos_dolar', 'punto_equilibrio_dolar',
    'punto_equilibrio_m3_dolar', 'precio_por_m3_dolar', 'porcentaje_inversion_dolar', 'proyecto_inversion_dolar',
    'beneficio_despues_proyecto_inversion_dolar', 'rentabilidad_despues_inversion_dolar', 'proyecto_inversion_pesos',
    'beneficio_despues_proyecto_inversion_pesos', '$/m3', 'objetivo_m3_venta', '%_Cumplimiento',
    'IngresosTurno1', 'IngresosTurno2', 'IngresosTurno3', 'EficienciaTurno1', 'EficienciaTurno2', 'EficienciaTurno3',
    '%_costos_fijos', '%_costos_variables', '%_impuesto', '%_costos_ingreso', '%_peso_ventas_ingreso',
    'Flete $', 'Camion Propio $', 'Ahorro $', 'Flete USD', 'Camion Propio USD', 'Ahorro USD',
]


# ---------------- Power BI (API pública del tablero publicado) ----------------
def _post(path, body):
    req = urllib.request.Request(CLUSTER + path, data=json.dumps(body).encode(), headers={
        'X-PowerBI-ResourceKey': RESOURCE_KEY, 'Content-Type': 'application/json', 'Accept-Encoding': 'gzip'})
    raw = urllib.request.urlopen(req, timeout=180).read()
    try:
        raw = gzip.decompress(raw)
    except OSError:
        pass
    return json.loads(raw)


def _modelo():
    req = urllib.request.Request(f'{CLUSTER}/public/reports/{RESOURCE_KEY}/modelsAndExploration?preferReadOnlySession=true',
                                 headers={'X-PowerBI-ResourceKey': RESOURCE_KEY, 'Accept-Encoding': 'gzip'})
    raw = urllib.request.urlopen(req, timeout=180).read()
    try:
        raw = gzip.decompress(raw)
    except OSError:
        pass
    m = json.loads(raw)['models'][0]
    return m['id'], m['dbName']


MODEL_ID, DB_NAME = None, None


def consulta(entidad, columnas=(), medidas=(), agregados=(), filas=30000):
    """Devuelve (nombres, filas). agregados: [(columna, función)] con 0=suma, 5=cantidad."""
    sel = [{'Column': {'Expression': {'SourceRef': {'Source': 't'}}, 'Property': c}, 'Name': c} for c in columnas]
    sel += [{'Measure': {'Expression': {'SourceRef': {'Source': 't'}}, 'Property': m}, 'Name': m} for m in medidas]
    sel += [{'Aggregation': {'Expression': {'Column': {'Expression': {'SourceRef': {'Source': 't'}}, 'Property': c}}, 'Function': f},
             'Name': f'{f}({c})'} for c, f in agregados]
    q = {'Version': 2, 'From': [{'Name': 't', 'Entity': entidad, 'Type': 0}], 'Select': sel}
    body = {'version': '1.0.0', 'cancelQueries': [], 'modelId': MODEL_ID, 'queries': [{'QueryId': '',
            'ApplicationContext': {'DatasetId': DB_NAME, 'Sources': [{'ReportId': 'x'}]},
            'Query': {'Commands': [{'SemanticQueryDataShapeCommand': {'Query': q, 'Binding': {
                'Primary': {'Groupings': [{'Projections': list(range(len(sel)))}]},
                'DataReduction': {'DataVolume': 4, 'Primary': {'Window': {'Count': filas}}}, 'Version': 1}}}]}}]}
    data = _post('/public/reports/querydata?synchronous=true', body)['results'][0]['result']['data']
    if 'dsr' not in data:
        raise RuntimeError(json.dumps(data)[:500])
    ds = data['dsr']['DS'][0]
    if 'PH' not in ds:
        raise RuntimeError(json.dumps(ds)[:500])
    dicts, esquema, ant, out = ds.get('ValueDicts', {}), None, None, []
    for ph in ds['PH']:
        for dm in ph.values():
            for r in dm:
                esquema = r.get('S', esquema)
                it, rep, nul, vals = iter(r.get('C', [])), r.get('R', 0), r.get('Ø', 0), []
                for i, s in enumerate(esquema):
                    if nul >> i & 1:
                        vals.append(None)
                    elif rep >> i & 1:
                        vals.append(ant[i])
                    else:
                        v = next(it)
                        vals.append(dicts[s['DN']][v] if 'DN' in s and isinstance(v, int) else v)
                ant = vals
                out.append(vals)
    return [s['Name'] if 'Name' in s else n for s, n in zip(sel, sel)], out


def _fecha(ms):
    return dt.datetime.fromtimestamp(ms / 1000, dt.timezone.utc).date() if ms is not None else None


def _num(v):
    return None if v in (None, '') else float(v)


def leer():
    global MODEL_ID, DB_NAME
    MODEL_ID, DB_NAME = _modelo()
    _, total = consulta('BASE CONSOLIDADA', agregados=[('IMPORTE', 5), ('IMPORTE', 0)])
    total_filas, total_importe = int(total[0][0]), float(total[0][1])

    cols = ['TIPO', 'FECHA', 'IMPUTACIÓN', 'DESCRIPCIÓN', 'CATEGORÍA PRODUCTO', 'Unidad de Negocio', 'fuente']
    _, filas = consulta('BASE CONSOLIDADA', cols, agregados=[('IMPORTE', 0), ('IMPORTE', 5)])
    mov = [{'fecha': str(_fecha(r[1])), 'tipo': r[0], 'imputacion': r[2], 'descripcion': r[3], 'categoria_producto': r[4],
            'unidad_negocio': r[5], 'fuente_original': r[6], 'importe': round(_num(r[7]) or 0, 2), 'cantidad': int(r[8])}
           for r in filas if r[1] is not None]
    n, imp = sum(m['cantidad'] for m in mov), sum(m['importe'] for m in mov)
    if n != total_filas or abs(imp - total_importe) > 1:
        raise RuntimeError(f'Extracción incompleta: {n}/{total_filas} filas, {imp:.2f}/{total_importe:.2f}')

    _, r = consulta('MEP', ['MES-AÑO', 'MEP'])
    mep = [{'anio': _fecha(x[0]).year, 'mes': _fecha(x[0]).month, 'cotizacion': _num(x[1])} for x in r if x[0] and x[1]]
    _, r = consulta('IPM', ['MES-AÑO', 'IPM'])
    ipm = [{'anio': _fecha(x[0]).year, 'mes': _fecha(x[0]).month, 'indice': _num(x[1])} for x in r if x[0] and x[1]]
    _, r = consulta('Ventas_m3', ['Periodo', 'Producto'], agregados=[('m3', 0)])
    acc = defaultdict(float)
    for x in r:
        if x[0] and x[1]:
            f = _fecha(x[0]); acc[(f.year, f.month, x[1])] += _num(x[2]) or 0
    m3 = [{'anio': a, 'mes': m, 'producto': p, 'm3': v} for (a, m, p), v in acc.items()]

    res = []
    for i in range(0, len(MEDIDAS), 6):
        grupo = MEDIDAS[i:i + 6]
        try:
            _, r = consulta('BASE CONSOLIDADA', ['AÑO', 'MES'], grupo)
        except Exception as e:                                    # una medida rota no frena el resto
            print('  medidas salteadas', grupo, str(e)[:120], file=sys.stderr)
            continue
        for x in r:
            for nombre, v in zip(grupo, x[2:]):
                if v is not None and x[0] and x[1]:
                    res.append({'anio': int(x[0]), 'mes': int(x[1]), 'indicador': nombre, 'valor': _num(v)})

    _, r = consulta('CF_Tablero', ['Periodo', 'MesNum', 'Bloque', 'Orden', 'Etiqueta', 'Importe', 'Pct', 'Importe2', 'Texto', 'Sub'])
    cf = [{'periodo': int(x[1]), 'bloque': x[2], 'orden': x[3], 'etiqueta': x[4], 'importe': _num(x[5]), 'pct': _num(x[6]),
           'importe2': _num(x[7]), 'texto': x[8], 'sub': x[9]} for x in r if x[1] and x[2]]
    return {'mvm_movimientos': mov, 'dolar_mep': mep, 'ipm_mensual': ipm, 'mvm_ventas_m3': m3, 'mvm_resultados': res, 'mvm_cf_tablero': cf,
            'control': {'filas': total_filas, 'importe': total_importe}}


# ---------------- Neon (HTTP, una transacción) ----------------
INSERTS = {
    'mvm_movimientos': ("INSERT INTO mvm_movimientos(fecha, tipo, imputacion, descripcion, categoria_producto, unidad_negocio, fuente_original, importe, cantidad, lote_id) "
                        "SELECT fecha, tipo, imputacion, descripcion, categoria_producto, unidad_negocio, fuente_original, importe, cantidad, 3 FROM jsonb_to_recordset($1::jsonb) "
                        "AS x(fecha date, tipo text, imputacion text, descripcion text, categoria_producto text, unidad_negocio text, fuente_original text, importe numeric, cantidad int)"),
    'dolar_mep': ("INSERT INTO dolar_mep(anio, mes, cotizacion, lote_id) SELECT anio, mes, cotizacion, 3 FROM jsonb_to_recordset($1::jsonb) AS x(anio int, mes int, cotizacion numeric) "
                  "ON CONFLICT (anio, mes) DO NOTHING"),
    'ipm_mensual': ("INSERT INTO ipm_mensual(anio, mes, indice, lote_id) SELECT anio, mes, indice, 3 FROM jsonb_to_recordset($1::jsonb) AS x(anio int, mes int, indice numeric) "
                    "ON CONFLICT (anio, mes) DO NOTHING"),
    'mvm_ventas_m3': ("INSERT INTO mvm_ventas_m3(anio, mes, producto, m3, lote_id) SELECT anio, mes, producto, m3, 3 FROM jsonb_to_recordset($1::jsonb) "
                      "AS x(anio int, mes int, producto text, m3 numeric) ON CONFLICT (anio, mes, producto) DO NOTHING"),
    'mvm_resultados': ("INSERT INTO mvm_resultados(anio, mes, indicador, valor, lote_id) SELECT anio, mes, indicador, valor, 3 FROM jsonb_to_recordset($1::jsonb) "
                       "AS x(anio int, mes int, indicador text, valor numeric) ON CONFLICT (anio, mes, indicador) DO NOTHING"),
    'mvm_cf_tablero': ("INSERT INTO mvm_cf_tablero(periodo, bloque, orden, etiqueta, importe, pct, importe2, texto, sub, lote_id) "
                       "SELECT periodo, bloque, orden, etiqueta, importe, pct, importe2, texto, sub, 3 FROM jsonb_to_recordset($1::jsonb) "
                       "AS x(periodo int, bloque text, orden int, etiqueta text, importe numeric, pct numeric, importe2 numeric, texto text, sub text)"),
}


def cargar(datos):
    url = os.environ['DATABASE_URL']
    host = url.split('@')[1].split('/')[0]
    qs = [{'query': f'DELETE FROM {t} WHERE lote_id = {LOTE} AND ' + ('true' if t == 'mvm_cf_tablero' else 'cargado_por IS NULL'), 'params': []}
          for t in INSERTS]
    for t, sql in INSERTS.items():
        filas = datos[t]
        for i in range(0, len(filas), 4000):
            qs.append({'query': sql, 'params': [json.dumps(filas[i:i + 4000], ensure_ascii=False)]})
    c = datos['control']
    qs.append({'query': "INSERT INTO auditoria(usuario_id, accion, detalle) VALUES (NULL, 'importar_powerbi_mvm', $1::jsonb)",
               'params': [json.dumps({t: len(datos[t]) for t in INSERTS} | {'filas_tablero': c['filas']})]})
    req = urllib.request.Request(f'https://{host}/sql', data=json.dumps({'queries': qs}).encode(), headers={
        'Content-Type': 'application/json', 'Neon-Connection-String': url})
    try:
        urllib.request.urlopen(req, timeout=600).read()
    except urllib.error.HTTPError as e:
        raise SystemExit(f'Neon {e.code}: {e.read().decode()[:800]}')


if __name__ == '__main__':
    d = leer()
    for t in INSERTS:
        print(f'{t}: {len(d[t])} filas')
    print(f"control: {d['control']['filas']} movimientos del tablero, importe total {d['control']['importe']:,.2f}")
    if '--solo-leer' not in sys.argv:
        cargar(d)
        print('Cargado en Neon (lote 3).')
