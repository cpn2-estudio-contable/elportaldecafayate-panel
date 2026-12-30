# API · El Portal de Cafayate

Cloudflare Worker `portal-api` publicado en https://api.elportaldecafayate.com.ar.
Se despliega solo (Workers Builds) cada vez que cambia esta carpeta en `main`.

- Datos y usuarios: Neon Postgres (funciones `auth_*` y `api_datos`).
- Secrets `DATABASE_URL`, `ANTHROPIC_API_KEY`, `SMTP_USER`, `SMTP_PASS`, `DATAPOS_API_KEY`, `DATAPOS_API_SECRET`: se cargan en Cloudflare (Settings > Variables and secrets, tipo Secret). Nunca en el repo.
- DATAPOS: `datapos.js` trae de la API de DATAPOS liquidaciones, impuestos, ventas, calendario y contracargos y los guarda en Neon (`db/21_datapos.sql`). Corre sola todos los días a las 7:00 (cron `0 10 * * *` UTC en `wrangler.jsonc`) con los últimos 45 días y lo que se cobra en los próximos 60. Cada corrida queda en `datapos_sync`.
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
| /api/reclamo | POST | sí — Mail al estudio que sale del chat del asistente cuando la IA no pudo resolver la consulta (la IA responde con `derivar` y el usuario revisa y envía): `{ descripcion, seccion?, historial?, adjuntos?: [{nombre, tipo, datos (base64), texto? (Excel en CSV)}] }`. Hasta 5 archivos de 5 MB, 15 MB en total (PNG/JPG/WebP, PDF, Excel). La IA resume la charla y sale con los adjuntos a `RECLAMOS_MAIL` (variable del Worker; si no está, pablonahuelch@hotmail.com) con número OBS-AAAAMMDD-XXXX. `/api/ia/operario` también acepta `adjuntos` (capturas, PDF o Excel que mira la IA) |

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
- Asistente de carga (operarios): `api/ia-carga.js` + `api/manual-carga.js` (manual de cada sección de `carga-ia.html`: actualizarlo cuando cambie una pantalla).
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

## Bases de los operarios: caja, administración y avisos (`db/16_bases_operarios.sql`)

Reemplaza los dos Excel "MODELO BASE" (la planilla de la caja de playa y la de administración).
Cada usuario ve sólo sus formularios y, cuando carga algo que le importa al otro, el otro recibe un aviso.

- `perfiles_carga` (`usuario_id`, `formularios[]`, `fuentes[]`): qué pestañas y qué cajas ve cada operario. Sin perfil propio, un operario
  ve lo de antes; el auditor ve todo. Formularios: `caja`, `arqueo`, `cierre`, `playa`, `banco`, `pagos`, `prestamos`, `precios`, `stock`, `seg`.
- `fuentes.lleva_saldo` + `caja_saldos_iniciales`: las cajas con saldo (Caja Playa, Caja Refishop) calculan su saldo solas (`caja_saldo_al`).
- `terceros`: a dónde van los depósitos y con quién hay préstamos (Refinor, Servicio San Roque, acreedores, socios…).
- `depositos`: cada depósito de la caja (`sale_de_caja`) o pago desde el banco, con destino y control en el banco.
- `prestamos` + `prestamo_movimientos`: entregas, devoluciones, compensaciones e intereses, con cheques y vencimiento.
- `precios_combustible`, `caja_arqueos`, `cierre_diferencias` (faltantes y sobrantes por playero), `avisos` + `avisos_leidos`.
- `movimientos` suma `cliente_id`, `tercero_id`, `playero_id`, `prestamo_id`, `cierre_id`, `par_id` (pase entre cajas) y `hora`.

Automatismos (triggers y `caja_guardar`; no corren mientras se migra, `portal.migrando = 'si'`):
depósito de caja → aviso a administración (`pagos`) · cobranza de cuenta corriente → cuenta del cliente + aviso (`playa`) ·
pase entre cajas → la otra punta en la otra caja · tiradas de un cierre nuevo → aviso a la caja · faltante de turno o arqueo fuera de
tolerancia → aviso · cambio de precio → aviso a la caja · anular un movimiento anula su depósito, cobranza, préstamo y la otra punta del pase.
Los avisos calculados (tiradas por recibir, depósitos sin controlar, cheques que vencen en 7 días) se arman al pedirlos.

Rutas:
- `GET /api/perfil` (`perfil_carga`): formularios, cajas con saldo, conceptos, clientes, terceros, préstamos, productos y avisos sin leer.
- `GET|POST /api/perfiles` (`perfiles_listar`, `perfil_guardar`): auditor, `{usuario_id, formularios[], fuentes[]}`.
- `GET /api/avisos` (`avisos_listar`) · `POST /api/avisos/leido` (`aviso_leido`): `{ids: [...]}`.
- `POST /api/caja` (`caja_guardar`): `{fuente_id, fecha, concepto_id, importe, turno, comprobante, observacion, cliente_id, tercero_id,
  prestamo_id, playero_id, fuente_destino_id, sentido: entra|sale}`. Lo que pide cada concepto lo dicen `pide_cliente`, `pide_tercero`,
  `pide_prestamo`, `pide_destino`, `pide_sentido`.
- `GET /api/caja/libro?fuente_id&desde&hasta` (`caja_libro`): movimientos con saldo, días, control por turno (efectivo del cierre contra lo
  que entró a la caja), tiradas por recibir y último arqueo.
- `POST /api/caja/tiradas` (`tiradas_recibir`): `{fuente_id, ids[]}` · `POST /api/caja/arqueo` (`arqueo_guardar`): `{fuente_id, fecha, billetes{}, otros, observacion}`.
- `GET|POST /api/depositos` (`depositos_gestion`): `?desde&hasta` · `{controlar: [ids]}` · `{alta: {fecha, importe, tercero_id, comprobante, observacion, prestamo_id}}`.
- `GET|POST /api/prestamos` (`prestamos_gestion`): listado · `{alta}` · `{mov}` · `{cheque: {id, estado}}` · `{cancelar: id}`.
- `GET|POST /api/precios` (`precios_gestion`): historia · `{fecha, turno, precios: [{producto_id, precio}]}`.

Migración de 2026 (enero a la fecha): se hizo una sola vez con un script local que lee las dos planillas y genera el SQL de datos. Ni el
script ni el SQL se suben al repositorio (tienen nombres de clientes, personas e importes). El control final: el saldo de la Caja Playa en
el sistema al 15/12/2026 es igual al de la planilla.

## Banco: extracto detallado y conciliación (`db/17_banco_conciliacion.sql`)

- `banco_movimientos`: cada línea del extracto (fecha, referencia, causal, concepto, importe, saldo), clasificada por `banco_clasificar` en QR, tarjetas, depósitos en efectivo, transferencias recibidas, cuenta propia y débitos (comisiones, IVA, Ley 25413, retenciones, sueldos, etc.). Re-subir el mismo archivo no duplica: la clave única es fecha + referencia + causal + importe + saldo. `banco_dias` / `banco_grupos` se reconstruyen desde el detalle.
- `banco_conciliacion`: el vínculo entre la línea del banco y lo anotado en la plataforma (depósito de caja, movimiento o cobranza), en modo `auto`, `manual` o `creado`.
- `banco_conciliar` cruza, dentro de `dias_conciliacion` días:
  1. uno a uno por importe, priorizando el CUIT;
  2. los depósitos en efectivo del día contra los depósitos de caja;
  3. varias transferencias de un mismo día contra un solo registro;
  4. comisiones, IVA, impuesto al débito y retenciones, que se convierten en un gasto del día;
  5. las transferencias de clientes con CUIT conocido, que generan la cobranza;
  6. QR y tarjetas, que quedan como ventas, neto de `comision_qr`.

  Lo que no cruza queda "por revisar" (del banco) o "sin respaldo en el banco" (de la plataforma), con aviso a quien lo cargó.
- La subida del Excel de Banco Macro se hace desde la pestaña Bancos de `carga-ia.html`. Pueden hacerlo los dos perfiles.
- Rutas:
  - `POST /api/banco/movimientos`, por lotes, con `conciliar {desde, hasta}` en el último;
  - `GET /api/banco/conciliacion?desde&hasta`;
  - `POST /api/banco/conciliacion`, con las acciones `cliente`, `revisado`, `pendiente`, `vincular`, `desvincular`, `avisar` y `conciliar`.
- Precios: si un cierre de turno trae un precio distinto al vigente, el trigger `precio_desde_cierre` lo registra en `precios_combustible` y avisa.

## Ver como cada operario (`db/18_ver_como.sql`)

- `GET /api/perfil?como=<usuario_id>` y `GET /api/avisos?como=<usuario_id>`: el auditor recibe las pestañas, cajas, conceptos y avisos tal como los ve ese operario. Además, `usuarios_carga` trae la lista de operarios para el selector y `viendo_como` dice a quién se está mirando.
- En `carga-ia.html` el auditor tiene el selector "Ver como" arriba a la derecha y la barra se pone amarilla mientras mira. Lo que cargue en ese modo queda a su nombre, y no marca como leídos los avisos del operario.

## Carga manual (sin PDF ni Excel) (`db/19_carga_manual.sql`)

Para Emiliano y Viviana (y el auditor). Sirve cuando no está el archivo o la IA no lo puede leer. Lo cargado a mano pasa por los mismos controles que lo importado.
- **Cierre de turno**: botón "Cargar el cierre a mano" en la pestaña Cierre. `POST /api/cierre/manual` (`cierre_manual_iniciar`) abre una lectura vacía (`archivo_hash = 'manual:…'`) y el operario completa el mismo formulario
  (litros × precio completa el importe). Se confirma con `POST /api/cierre/confirmar`, sin cambios en esa función: descuenta stock, controla duplicados, tiradas y remitos, y calcula la diferencia de caja.
  El cierre queda con `cierres_turno.carga_manual = true` (lo pone un trigger) y en la lista aparece la marca "manual".
- **Bancos**: botón "Cargar movimientos a mano" en la pestaña Bancos. Un renglón por movimiento (fecha, tipo, detalle con nombre y CUIT, comprobante, importe, saldo opcional).
  El tipo agrega al concepto la palabra que usa el banco (TRANSF, DEPOSITO EFECTIVO, COMISION…), así `banco_clasificar` lo agrupa igual que el extracto.
  Se guarda con `POST /api/banco/movimientos` (`archivo = 'Carga manual'`, causal `MANUAL`) en la misma cuenta que el último extracto de ese banco, y se concilia.

## Se quitó la pantalla de carga vieja (`carga.html`)

Era la primera proyección (Ingreso / Gasto / Mov. de caja con "Lo diario de hoy"). Cargaba movimientos sueltos, sin los automatismos de `caja_guardar`
(depósito para controlar con el banco, cobranza en la cuenta del cliente, la otra punta del pase, avisos) y repetía lo que hoy sale solo del banco.
Ahora todos cargan en `carga-ia.html`. En el sitio, `carga.html` sólo redirige a `carga-ia.html`, para que no fallen los favoritos viejos.
- La **Revisión** de cargas pendientes u observadas pasó a una pestaña de `carga-ia.html`, sólo para el auditor (`/api/carga/lista` y `/api/carga/revisar`).
  El aviso de "cargas para revisar" del panel de Administración abre `carga-ia.html#revision`.
- La configuración (conceptos, cajas, usuarios) sigue en `panel.html` › Configuración. El auditor vuelve al panel con el botón "Administración".

## Cash flow con la base real (db/20_cashflow_real.sql)

- `/api/data?anio=&mes=`: septiembre 2026 sigue saliendo de `cashflow_semanal` (planilla del informe, `periodo.modo = 'planilla'`).
  Desde octubre `api_datos` usa `cashflow_real(anio, mes)` (`modo = 'real'`), con las mismas líneas y semanas 1–7 / 8–14 / 15–21 / 22–28 / 29–fin.
- Cada línea trae `o: {mig, nuevo, banco}`: migrado de planillas (`lote_id`), cargado en la plataforma, o extracto sin registro vinculado.
- `periodo.cobertura`: días con cierre, días con extracto por banco, hasta cuándo hay migrado y desde cuándo hay carga nueva.
- `terceros.linea_cf` dice a qué línea va lo pagado a cada tercero (proveedores → Compra combustible; acreedores → Pago préstamo NO BANCARIO).
- Sin extractos, los cobros con tarjeta, QR y transferencias no aparecen: el panel lo avisa.

## DATAPOS (db/21_datapos.sql)

| Ruta | Método | Quién | Para qué |
|---|---|---|---|
| /api/datapos/resumen | GET | reportes o auditor | `?desde&hasta` (fecha de liquidación; por defecto el mes en curso): costo por procesadora, impuestos y retenciones, IIBB por concepto, a acreditar, calendario, alertas y última sincronización |
| /api/datapos/sincronizar | POST | auditor | `{desde?, hasta?}` (máximo 120 días): trae de DATAPOS en el momento, sin esperar la corrida diaria |

## Conciliación de tarjetas por turno (`db/22_conciliacion_tarjetas.sql` + `api/conciliacion.js`)

Primer paso de todas las conciliaciones: las tarjetas de cada planilla contra las ventas de DATAPOS en ese horario. Pestaña "Conciliación de tarjetas" (formulario `conc`: Viviana y el auditor).
- **Sólo se guardan totales**: `datapos_turnos` (por turno y procesadora), `datapos_dias` (sin hora, extracciones y transferencias netas) y `conciliacion_turnos` (lo que se resolvió).
  Las operaciones se piden en vivo a la API y no se guardan.
- **Turnos**: T1 22 a 06 (fecha del día en que termina), T2 06 a 14, T3 14 a 22. La ventana de cada turno sale del "Desde/Hasta" del PDF; si no está, del horario teórico.
  Los cierres migrados de las planillas viejas (T1 mañana, T2 tarde, T3 noche) no se renombran: `cierre_franja` los ubica por su horario.
- **Caja real** = diferencia de caja de la planilla − (tarjetas de la planilla − tarjetas reales). El cierre original no se toca.
- **Extracciones de efectivo**: la planilla las anota aparte y Payway las informa sin hora ni terminal; se comparan por día.
- Si más del 25 % del día vino sin hora (Payway hasta el 25/11/2026) el turno queda `sin_hora`: no se puede partir.
- **Banco**: transferencias y QR netas de arancel (por `fecha_pago`) y liquidaciones de tarjetas contra el extracto de Macro. Los fines de semana se suman al siguiente día con extracto.

| Ruta | Método | Para qué |
|---|---|---|
| /api/conciliacion | GET | `?desde&hasta`: turnos, totales por día y `refrescar` (días a volver a pedir) |
| /api/conciliacion | POST | `{corregir: {cierre_id, tarjetas, nota}}` · `{justificar: {cierre_id, nota}}` · `{reabrir: cierre_id}` |
| /api/conciliacion/actualizar | POST | `{desde, hasta, pagos?}`: suma en vivo y guarda los totales (la pantalla lo pide de a pocos días) |
| /api/conciliacion/operaciones | GET | `?franja=AAAA-MM-DD HH:MM:SS`: detalle en vivo de un turno |
| /api/conciliacion/banco | GET | `?desde&hasta`: DATAPOS contra el extracto, por día |

## DDJJ Res. 1104 (`db/23_ddjj_1104.sql` + `ddjj.js` y `panel.html` del repo del sitio)

Declaración mensual de precios y volúmenes ante la Secretaría de Energía. Panel "DDJJ Res 1104", debajo de Chat IA, sólo para el auditor.
- **Sólo se guardan** el CUIT y el número de operador (`parametros_carga.ddjj_1104`). La declaración y el TXT se arman en el navegador y no se almacenan.
- **Litros**: suma de los cierres de turno no anulados del mes. **Precio**: el del último turno del mes con ventas de ese producto, en pesos enteros; sin cierres, el último de la lista.
  Los dos se pueden corregir en pantalla. Avisa si faltan cierres con litros o si hay un precio de lista posterior distinto.
- **Impuestos por litro** (ICL, dióxido de carbono, tasas): se cargan cada mes. Sin impuestos = (precio − impuestos) / 1,21 con 3 decimales; IVA = la diferencia.
- **TXT** `EXPORTAAAAMM.txt`: UTF-8, CRLF, `;`, punto decimal, volumen en m³, destino 4 "Al público". Productos: 2 súper, 19 gasoil grado 2, 21 gasoil grado 3, 3 premium.

| Ruta | Método | Quién | Para qué |
|---|---|---|---|
| /api/ddjj1104 | GET | auditor | `?anio&mes`: configuración, litros, último precio y turnos con litros |
| /api/ddjj1104 | POST | auditor | `{cuit, operador}` |
