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
| /api/indicadores | GET | sí (reportes) — `?anio&mes`: pesos constantes (IPC), liquidez de corto plazo, punto de equilibrio en m³ y datos faltantes |
| /api/ayuda | POST | sí — Ayuda del estudio: `{ consulta, origen: ia/manual, pregunta_ia?, vista?, email? }`. Sale desde SMTP_USER a los auditores con mail confirmado, con Reply-To del usuario |

## Módulo de carga de datos, parámetros y usuarios

Cada ruta llama a una función de la base `fn(token, datos jsonb)` que controla el permiso (ver `db/05_carga.sql`).
Operario: carga y ve lo suyo. Auditor: además revisa, define parámetros y gestiona usuarios.

| Ruta | Método | Quién | Para qué |
|---|---|---|---|
| /api/carga/inicio | GET | carga | Conceptos, cajas y reglas para el formulario (`?todos=true`: incluye desactivados, auditor) |
| /api/carga | POST | carga | Nueva carga `{concepto_id, fuente_id, fecha, importe, medio_pago, turno, comprobante, observacion, periodo}` |
| /api/carga/lista | GET | carga | `?desde&hasta&estado&origen&fuente_id&concepto_id&usuario_id` (operario: solo lo suyo) |
| /api/carga/anular | POST | carga | `{id, motivo}` (operario: lo suyo, dentro del plazo o si fue observado) |
| /api/carga/resumen | GET | carga | `?anio&mes`: pendientes del mes; al auditor le suma el análisis (fijo/variable, naturaleza, centro, concepto) |
| /api/carga/revisar | POST | auditor | `{ids, estado: aprobado/observado/pendiente, nota}` |
| /api/param/concepto | POST | auditor | Alta/edición de un concepto y sus parámetros |
| /api/param/fuente | POST | auditor | Alta/edición de una caja o cuenta |
| /api/param/general | POST | auditor | `{dias_retroactivos, horas_edicion, revision, medios_pago, turnos}` |
| /api/usuarios | GET | auditor | Lista de usuarios y roles |
| /api/usuarios | POST | auditor | `{dni, nombre, rol}`: alta con contraseña inicial 12345 (cambio obligatorio) |
| /api/indicadores/carga | GET | auditor | `?anio&mes`: IPC, rubros de corto plazo, m³ vendidos y clasificación fijo/variable para cargar |
| /api/indicadores/cargar | POST | auditor | `{tipo: ipc, anio, mes, indice}` · `{tipo: posicion, anio, mes, filas:[{rubro, importe, observacion}]}` · `{tipo: volumen, anio, mes, filas:[{producto, m3, venta, costo_compra}]}` · `{tipo: pe_linea, patron, comportamiento}`. Todo o nada |
| /api/usuarios/actualizar | POST | auditor | `{id, accion: blanquear/activar/desactivar/rol/nombre, rol?, nombre?}` |
| /api/informes | GET | reportes | `?anio&mes`: informes mensuales con indicadores y autor; con anio y mes, también la autoría de cada dato del mes |
| /api/informes | POST | auditor | `{anio, mes, titulo, emisor?, resumen?, secciones:[{titulo,texto}], indicadores:[{clave, etiqueta, valor, unidad, referencia?}], estado}` |
| /api/lotes | GET | auditor | Lotes de migración/importación (quién figura como autor y cuántos datos tiene cada uno) |
| /api/lotes/asignar | POST | auditor | `{lote_id, usuario_id}`: cuando se identifica quién hizo esa carga, pasa a figurar como autor |
| /api/mvm/comparar | GET | reportes | `?anio&mes`: por mes, cada indicador de MVM al lado del nuestro (m³, precio y costo por m³, margen, fijos, punto de equilibrio, beneficio) con la diferencia |
| /api/mvm/historico | GET | reportes | `?anio`: resultados mensuales en USD MEP del tablero Power BI de MVM (ene-2024 a oct-2026) y m³ por producto |


## Asistente IA del tablero
- Servidor: `api/ia.js` (modelo fijo `claude-haiku-5-5`) + `api/panel-contexto.js` (arma los datos de los paneles e indicadores ya calculados).
- Frontend: `web/asistente.js`, se agrega a `panel.html` con `<script src="asistente.js" charset="utf-8" defer></script>`.

## Indicadores de gestión (`db/06_indicadores.sql`)
Migración aditiva: correrla como `portal_owner` después de `05_carga.sql`. Todo en pesos; nada en dólares.
- **Pesos constantes**: `ipc_mensual` (IPC nivel general INDEC). Cada mes se lleva a pesos del mes analizado: importe × IPC base / IPC del mes.
- **Liquidez de corto plazo**: `rubros_corto_plazo` + `posicion_corto_plazo` (saldos al cierre). Caja y bancos sale sola del saldo final del cash flow
  (si es negativo pasa al pasivo como descubierto). Liquidez corriente, prueba ácida, liquidez inmediata, capital de trabajo y días de caja.
- **Punto de equilibrio en m³**: `ventas_volumen` (m³, venta y costo de compra por producto) + `pe_lineas` (qué línea del cash flow es fija,
  variable, cuota de préstamo, margen de tienda o no entra). Margen de contribución por m³ = (venta − costo de compra − otros variables) / m³;
  equilibrio = fijos netos / margen por m³, con y sin cuotas de préstamos; margen de seguridad = 1 − equilibrio / vendido.
- `api_indicadores(anio, mes)` devuelve todo calculado (más la serie del año y lo que falta cargar); el asistente lo recibe en su contexto
  (`contextoIndicadores` en `panel-contexto.js`). Semáforos en `parametros_carga.umbrales_indicadores`.

## Autoría de los datos (`db/08_autoria_informes.sql`)
Todo dato tiene autor: `cargado_por` (usuario del panel, lo pone la función de carga con la sesión) o `lote_id` (`lotes_carga`).
Un CHECK impide guardar un dato sin ninguno de los dos. `autor_json(usuario, lote)` arma lo que se muestra:
- Lote 1 · **Migración de datos (planillas anteriores)**: todo lo que había antes del panel (movimientos, cash flow, mensuales, presupuesto, cobertura, IPC).
- Lote 2 · **MVM Consultora**: Informe Ejecutivo Octubre 2026 (`informes_mensuales` + `informe_indicadores`).
- Lote 3 · **Tablero Power BI MVM Consultora**: ver abajo.
Si se identifica quién hizo una carga de lote, `POST /api/lotes/asignar` y ese usuario sale como autor. `api_datos` suma `autoria` (quién cargó cada parte del mes),
`informe` (último informe publicado) y el autor de cada movimiento (`a`).

## Historia de MVM Consultora (`db/09_mvm_powerbi.sql` + `tools/powerbi_mvm.py`)
Del tablero Power BI publicado se importaron: `mvm_movimientos` (base consolidada, 33.868 movimientos ene-2024 a oct-2026),
`dolar_mep`, `ipm_mensual`, `mvm_ventas_m3`, `mvm_resultados` (medidas del tablero por mes; vista `mvm_resultados_mes`) y `mvm_cf_tablero`.
Controlado contra el Informe Octubre 2026: neto acumulado Ene-Oct USD 57.833, USD 63/m³ (2025: 45), octubre -USD 11.147 (-4,49 %).
No se mezclan con las tablas del panel. Para volver a importar: `DATABASE_URL=... python3 tools/powerbi_mvm.py` (reemplaza sólo el lote 3).

## Volumen y comparación con MVM (`db/10_volumen_y_comparacion.sql`)
`ventas_volumen` se completó con 29 meses del Power BI (fila "Combustibles (total)", lote 3): m³ de `mvm_ventas_m3`, venta = ingresos de combustible de la playa,
costo = COMPRA COMBUSTIBLE. Con eso nuestro punto de equilibrio se calcula con nuestras fórmulas; `comparacion_mvm_mes` lo pone al lado del de MVM.
No se fuerza que coincidan: la diferencia queda a la vista para revisar criterios (por ejemplo, qué es costo fijo).

## Carga con IA para operarios (`db/12_carga_ia.sql` + `api/ia-carga.js` + `web/carga-ia.html`)
Migración aditiva: correrla como `portal_owner` después de `11_fuentes_importadas.sql`. Pantalla: `carga-ia.html` (usa la sesión del portal; permiso `puede_cargar`).
Los archivos **no se guardan**: sólo su huella sha-256 (para no cargar dos veces el mismo) y lo que leyó la IA (`ia_lecturas`), para comparar con lo confirmado.

- **Cierre de turno (PDF)** `POST /api/ia/cierre {nombre, pdf(base64)}`: la IA (salida JSON con esquema fijo) dice si es un cierre de turno y lo deja precargado:
  litros por producto, otros ingresos, cobros por medio (tarjetas por marca), gastos de caja y efectivo rendido. El operario edita y confirma con
  `POST /api/cierre/confirmar`: se guarda en `cierres_turno` (+ `cierre_combustible`, `cierre_cobros`, `cierre_gastos`, `cierre_otros_ingresos`),
  los litros se restan del stock (`stock_movimientos`) y lo que cambió respecto de la IA queda en `cambios`. Diferencia de caja mayor a `tolerancia_caja` → `observado`.
- **Bancos (Excel)** `POST /api/ia/banco {banco, nombre, filas}`: el navegador abre el Excel (SheetJS) y manda las filas; la IA sólo reconoce columnas y
  clasifica cada TIPO de movimiento (texto con los números como #); las sumas por día y grupo las hace `ia-carga.js` (exactas), con control
  saldo inicial + créditos − débitos = saldo final. `POST /api/banco/confirmar` guarda totales en `banco_dias` + `banco_grupos` (no cada operación).
- **Stock**: `GET /api/stock`, `POST /api/stock/movimiento {tipo: compra|medicion|ajuste, ...}`. Teórico = última medición + compras − ventas.
- **Seguimiento de cobros** `GET /api/seguimiento/cobros?anio&mes`: vendido por medio en los cierres vs acreditado en bancos (global, por marca y por día).
- **Asistente del operario** `POST /api/ia/operario {q, historial}` + `GET /api/operario/pendientes`: qué cierres (por turno) y extractos (días hábiles) faltan.
- Parámetros nuevos en `parametros_carga`: `bancos_carga`, `plazos_acreditacion`, `tolerancia_caja`, `dias_control_carga`, `inicio_carga_ia`. Productos y sus alias del PDF: `productos_combustible`.
- Cuando estén los Excel reales: ajustar `GUIA_BANCO` en `api/ia-carga.js`.

### Cierre de turno de Z-System (`db/13_cierre_zsystem.sql`)
Correr como `portal_owner` después de `12_carga_ia.sql` (se puede volver a correr). Adapta la lectura al PDF "Reimpresión de cierre de turno" de Z-System.
- La IA transcribe el PDF por secciones; `normalizarCierre` (en `ia-carga.js`, código y no IA) arma lo que confirma el operario: fecha y turno salen de la hora
  "Desde" (`inicio_turnos`), productos y clientes se reconocen por alias, y cada total del resumen se controla contra su detalle (y los surtidores contra los litros).
- `cierres_turno` guarda el resumen de Z-System (`sistema = 'zsystem'`, `total_bruto`, `total_remitos`, `total_tiradas`, `total_tarjetas`, `total_a_rendir`, `resumen_pdf`...).
  El **número de cierre** es único por centro de costo: una reimpresión no se carga dos veces. Los cierres anteriores quedan `generico`.
- **Tiradas** (`cierre_tiradas`): cada entrega de efectivo del playero al encargado; se avisa si falta un número en la numeración. `deposito_id` queda para el recorrido hasta el banco.
- **Remitos** (`cierre_remitos` + `clientes_remito`): uno por fila con su cliente (se crea solo; el nombre del PDF queda como alias). Ya no son un medio de cobro. `cobrado_en` queda para la cobranza.
- **Gastos**: `cierre_gastos` suma `empleado` y `concepto_id` (`conceptos_gasto`: fijo / variable / sin clasificar, lo clasifica el auditor con `POST /api/gasto/concepto`).
- **Totalizadores** de los surtidores en `cierre_totalizadores`. Detalle de tanques y mediciones del PDF se ignoran.
- `GET /api/playa/seguimiento?desde&hasta`: remitos por cliente (y sin cobrar), tiradas por cierre con huecos en la numeración, gastos por concepto. Pestaña "Remitos, tiradas y gastos" en `carga-ia.html`.

### Control previo del cierre (db/14_cierre_control_previo.sql)

Apenas la IA lee el PDF de un cierre, `POST /api/ia/cierre` llama a `cierre_control_previo` y agrega a la lectura
`duplicado` (true si el N° de cierre o la fecha y turno ya están cargados) y `controles` (avisos: reimpresión, tiradas o remitos
que ya figuran en otro cierre, cierres que faltan en la numeración). La pantalla lo muestra arriba de todo; `cierre_confirmar`
sigue bloqueando los duplicados al confirmar. Si la API de Claude rechaza el esquema JSON, `llamar` repite el pedido una vez
sin `output_config.format` (el esquema va en el prompt) y deja el mensaje de error en Cloudflare Observability.

### Playeros y cuenta corriente de clientes (db/15_playeros_cuentas.sql)

- `playeros`: una ficha por playero; se crea sola la primera vez que aparece en una tirada (trigger sobre `cierre_tiradas`, que guarda `playero_id`).
- `cliente_cobranzas`: lo que paga cada cliente con remito. Saldo = remitos de cierres no anulados − cobranzas no anuladas.
- `GET /api/playa/cuentas?desde&hasta[&cliente_id]` (`playa_cuentas`): rendiciones por playero (por día y turno) y cuenta de cada cliente;
  con `cliente_id`, sus movimientos: un renglón por turno con el total de sus remitos y uno por cobranza, con saldo acumulado.
- `POST /api/cliente/cobranza` (`cliente_cobranza`): `{cliente_id, fecha, importe, medio, detalle}` o `{anular: id}`.
