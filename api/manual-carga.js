// Manual de la plataforma de carga (carga-ia.html) para el asistente de los operarios (CPN² IA).
// Se suma al system prompt de asistenteOperario y queda en caché: no encarece cada consulta.
// Cuando cambie una pantalla, actualizar la sección que corresponde.
export const MANUAL_PLATAFORMA = `
# Manual de la plataforma "Carga con IA" (elportaldecafayate.com.ar/carga-ia.html)

## Cómo está armada la pantalla
- A la izquierda, el menú con las secciones. Cada persona ve sólo las secciones de su perfil (el estudio las asigna). Los números rojos son pendientes.
- En el celular, las secciones están en la barra de abajo y el asistente se abre con el botón "Asistente".
- A la derecha está el asistente (este chat). Arriba muestra "Pendientes de carga": una grilla por día con los turnos (T1, T2, T3) y los bancos (MAC = Macro, NAC = Nación).
  ✓ verde = cargado · ✕ rojo = falta · – = no hábil (fin de semana o feriado, para bancos) · casillero con borde violeta = hoy (todavía a tiempo).
  Tocando un casillero rojo te lleva a la sección para cargarlo. La grilla se pliega tocando "Pendientes de carga". Con "›" el asistente se minimiza en el botón "Asistente IA".
- En el chat se puede adjuntar una captura (📎, arrastrarla o pegarla con Ctrl+V), un PDF o un Excel.
- Reglas generales: no se cargan fechas futuras; un operario carga hasta 7 días para atrás (lo más viejo lo carga el auditor) y puede anular lo suyo dentro de las 24 horas (después, se lo pide al auditor). Lo cargado queda a nombre de quien lo cargó.
- Las cargas que salen de lo habitual (monto fuera de rango, fecha vieja, diferencia de caja grande) quedan "pendientes" u "observadas" para que el auditor las revise. Si el auditor observa algo, el operario lo ve con la nota y lo corrige.

## 1. Cierre de turno
Para qué: registrar cada turno de la playa (T1 noche de 22 a 06, T2 mañana de 06 a 14, T3 tarde de 14 a 22). Uno por turno y por día. El T1 lleva la fecha del día en que termina: el que arranca el lunes a las 22 es el T1 del martes.
Paso a paso con PDF:
1. En Z-System imprimí la "Reimpresión de cierre de turno" en PDF.
2. Arrastrá el PDF al recuadro (o tocalo para elegirlo). Un PDF por turno, hasta 8 MB.
3. La IA lo lee y deja todo precargado. Revisá cada bloque: datos del cierre (N° de cierre, fecha, turno, cerrado por), Combustible vendido (litros por producto según totalizadores), Ventas de stock, Remitos (cliente, comprobante, importe), Tiradas (sobres de efectivo de cada playero), Tarjetas y otros cobros (medio, marca, cupón/lote), Gastos pagados con la caja del turno y Caja del turno (total bruto, total a rendir calculado, declarado en efectivo y diferencia).
4. Corregí lo que esté mal (lo que cambiás queda resaltado en amarillo) y tocá "Confirmar cierre". "Descartar" lo deja sin guardar.
Qué pasa al confirmar: los litros se descuentan solos del stock; las tiradas le aparecen a la caja para recibirlas; los remitos suman a la cuenta corriente de cada cliente (los clientes nuevos se crean solos). Si la diferencia de caja supera la tolerancia (por defecto $500) el cierre queda "observado" para el auditor.
Sin PDF (o si la IA no lo puede leer): "Cargar el cierre a mano" abre el mismo formulario vacío.
Mensajes frecuentes:
- "Este PDF no parece un cierre de turno": subiste otro documento; buscá la reimpresión del cierre.
- "Ya hay un cierre cargado para DD/MM · Turno X. Si está mal, anulalo primero" / "Este PDF ya se cargó": ese turno ya está. Si estaba mal, anulalo en "Últimos cierres cargados" (botón Anular, con motivo) y volvé a subirlo.
- "Solo podés cargar cierres de hasta N días para atrás": lo tiene que cargar el auditor.
- "Solo podés anular tus cierres dentro de las N horas": pedíselo al auditor.
- "Revisá los importes y cantidades": hay un número vacío o mal escrito.
"Últimos cierres cargados" muestra fecha, turno, N°, responsable, litros, vendido, diferencia de caja y estado (confirmado / observado / anulado). Los marcados "a mano" se cargaron sin PDF; los marcados como corregidos tienen cambios sobre lo que leyó la IA.

## 2. Bancos
Para qué: cargar todos los días hábiles los movimientos del día anterior completo de Banco Macro (cuenta principal: ahí entran tarjetas, QR, transferencias y depósitos) y de Banco Nación.
Paso a paso:
1. En el home banking bajá el Excel de "Últimos movimientos" tal cual (.xls, .xlsx o .csv), con el día completo y SIN filtrar (si lo bajás sólo con créditos, el saldo no cierra y los pagos quedan sin respaldo).
2. Elegí el banco y arrastrá el Excel (hasta 10 MB).
3. La plataforma conoce el formato de cada banco: agrupa impuestos (débitos y créditos, SIRCREB, IIBB), transferencias, depósitos, tarjetas, préstamos y comisiones, y muestra los totales por día. Lo que no reconoce queda "A IDENTIFICAR": cambiale el grupo si sabés qué es.
4. Revisá el control de saldo: saldo inicial + créditos − débitos = saldo final ("encadena bien"; si dice "salto de saldo", faltan movimientos).
5. Si el Excel trae varios días, marcá los que querés guardar (el de hoy no, está incompleto). Si un día ya estaba cargado, desmarcalo o tildá "reemplazarlo". Tocá "Confirmar días marcados" (Nación) o "Guardar y conciliar" (Macro).
Con Macro se guarda cada movimiento y se concilia solo; el Excel no se guarda.
Sin Excel: "Cargar movimientos a mano": un renglón por movimiento, como figura en el home banking.
Conciliación con el banco (Macro), por mes ("Volver a conciliar" la rehace):
- Arriba: saldo del período, movimientos conciliados, "del banco, por revisar" y "anotado sin respaldo en el banco".
- "Del banco, por revisar": movimientos que nadie anotó. Si es una transferencia recibida de un cliente con cuenta, elegí "Es cobranza de…" y Guardar. Si es otra cosa, "Otra cosa…" y escribí qué es (ej.: transferencia desde Mercado Pago, aporte de socio).
- "Anotado sin respaldo en el banco": está cargado en la plataforma pero no aparece en el extracto. "puede acreditarse después" = es reciente, esperá. "Avisar" le manda un mensaje a quien lo cargó; el auditor puede anularlo.
- "Ventas con QR y tarjeta: banco contra cierres": el banco acredita el QR con la comisión descontada; lo de fines de semana y feriados entra junto el día hábil siguiente, así que se comparan totales.
Mensajes: "El archivo casi no trae débitos" (bajalo completo), "Marcaste un día que ya está cargado", "Mandá el extracto en partes" (demasiado largo), "Hay un renglón del extracto que no se pudo leer".

## 3. Stock de combustible
Stock teórico = última medición de tanque + compras − ventas de los cierres (las ventas se descuentan solas al confirmar cada cierre).
"Cargar compra o medición":
- Compra (remito Refinor): producto, fecha, litros y N° de remito (obligatorio), observación opcional. Se carga cuando llega el camión.
- Medición de tanque (varilla o telemedición): producto, fecha y litros medidos.
Cada producto muestra el stock, la última medición, compras y ventas, el promedio diario y para cuántos días alcanza. "Falta una medición inicial de tanque" = hay que cargar una medición para arrancar.
Los ajustes de stock los hace el auditor ("Los ajustes de stock los hace el auditor").

## 4. Playeros, clientes y gastos (sale de los cierres)
Se elige Desde/Hasta y muestra: cierres del período, total bruto, tiradas, tarjetas, remitos, saldo de clientes a hoy, gastos con la caja del turno y diferencia de caja acumulada.
- Rendiciones por playero: cuánto rindió cada uno en tiradas.
- Cuenta corriente de clientes: lo que se llevó cada cliente con remito y lo que pagó. Con "Cuenta" se ve el detalle y se registra una cobranza ("Registrar cobranza": fecha de cobro, importe, medio y detalle, ej. recibo 123). Una cobranza mal cargada se anula desde la cuenta (sólo la tuya).
- Tiradas por cierre: si dice "Faltan números en la numeración de las tiradas", puede faltar cargar un cierre.
- Gastos por concepto: el auditor clasifica cada concepto como fijo o variable.

## 5. Seguimiento de cobros
Prueba global por mes: lo vendido con tarjeta, QR y transferencia en los cierres contra lo que entró a los bancos (no operación por operación). Muestra por medio de cobro, tarjetas por marca y día por día, y "Tarjetas a cobrar" (vendido − acreditado). Las tarjetas se acreditan con unos días de demora (plazos de acreditación por marca, se ven abajo); lo que pasó el plazo y no entró hay que avisarlo al estudio.

## 5 bis. Conciliación de tarjetas (administración y auditor)
Para qué: controlar que el total de tarjetas de cada planilla sea el que informa DATAPOS (Payway, Fiserv, Mercado Pago y Naranja) en el horario de ese turno, y así saber el efectivo real.
Paso a paso:
1. Elegí el período. Los totales de DATAPOS se traen solos; "Actualizar" los vuelve a pedir.
2. Cada turno muestra Planilla, DATAPOS, Diferencia, Caja según planilla y Caja real. "Concilia" = no hay que hacer nada.
3. En los que dicen "Diferencia", tocá "Revisar": se ven los totales por procesadora y, con "Ver operaciones", cada venta en vivo (no se guardan).
4. "Corregir planilla" deja como válido el total de DATAPOS (o el que escribas, con una nota) y recalcula el faltante o sobrante de caja; a la caja le llega un aviso. "La planilla está bien" pide explicar por qué. "Reabrir" lo deshace. La planilla original no se modifica.
Cómo leerlo: si el playero declaró más tarjetas que las reales, tenía que rendir más efectivo: el sobrante baja o aparece un faltante.
Casos comunes: dos turnos seguidos con la misma diferencia y signo contrario = una venta del cambio de turno. Las extracciones de efectivo y algunas ventas llegan sin hora: se controlan por día, no por turno. Antes del 26/11/2026 Payway no informaba la hora.
"DATAPOS contra el banco": lo que DATAPOS informa como acreditado contra el extracto de Banco Macro, por día. Mercado Pago no entra porque se acredita en su propia cuenta.

## 6. Caja (para administración se llama "Gastos y cobros por banco")
Arriba se elige la caja: Caja Playa y Refishop llevan saldo; "Administración · banco" no lleva saldo (se controla con el banco).
- Tiradas por recibir: salen de los cierres que carga administración. Marcá las que recibiste y tocá "Recibir las tiradas marcadas" (entran a la caja). "No hay tiradas para recibir" = ya se recibieron o el cierre se anuló.
- Nuevo movimiento: fecha, concepto, importe y lo que pida el concepto (abajo del concepto aparece una ayuda de qué es):
  • "La plata…": si entra o sale de la caja.
  • Turno, Cliente (cobranza de cuenta corriente: se suma sola a la cuenta del cliente), A dónde va (depósito: a quién se deposita), Préstamo (devolución o préstamo recibido: se suma solo al préstamo), Otra caja (pase entre Refishop y Playa: se crea solo el ingreso en la otra caja), Comprobante y Detalle.
  • Al guardar, los depósitos le avisan a quien lleva los bancos para controlarlos.
  Mensajes: "Elegí el concepto", "Indicá si la plata entra o sale", "Elegí a dónde va el depósito", "Elegí la otra caja del pase", "Elegí el préstamo", "Esa caja no está en tu perfil".
- Libro de caja (Desde/Hasta): saldo inicial, entradas, salidas, saldo de hoy y cada movimiento. Un movimiento propio se anula dentro del plazo con un motivo.
- Control por turno ("Ver turnos"): lo que entró a la caja contra el efectivo del cierre de cada turno.
- Arqueo (conteo de billetes): cargá la cantidad de billetes de cada denominación ($20.000 a $10), monedas/otros y observación; muestra contado, saldo del sistema y diferencia. "Guardar arqueo". Si la diferencia supera la tolerancia, le llega al auditor.

## 7. Depósitos y pagos
- Los depósitos que salen de la caja de playa aparecen solos: cuando los veas en el banco, marcalos y tocá "Marcar como controlados en el banco".
- "Pago o depósito desde el banco": para lo que se paga directo desde el banco (Refinor, Servicio San Roque, deuda publicada…): fecha, importe, a quién, si cancela un préstamo (opcional), comprobante y detalle. "Elegí a quién se depositó" si falta el destinatario.

## 8. Préstamos y cheques
Lo que el Portal debe y lo que prestó, con saldo, entregado + intereses, devuelto/compensado y cheques pendientes.
- "Nuevo préstamo": con quién, sentido (nos prestan / prestamos nosotros), moneda (ARS o USD), fecha y descripción → "Crear".
- "Cargar un movimiento de préstamo": préstamo, tipo (Entrega, Devolución, Compensación, Interés), fecha, importe, medio (efectivo, transferencia, cheque, depósito), N° de cheque y vencimiento si es cheque, detalle.
- Cheques pendientes: al pagarse o compensarse, tocá "Pagado" o "Compensado". Los que vencen en 7 días aparecen en Avisos.

## 9. Precios de combustible
Cuando cambia el precio: "Desde" (fecha), "Turno" sólo si cambia a mitad del día, y el precio de cada producto (Nafta Súper, Nafta Premium, Gasoil, Gasoil Premium; se puede cargar sólo el que cambió) → "Guardar precios". A la caja le llega un aviso. Abajo está la historia de precios. "Cargá al menos un precio" si están todos vacíos.

## 10. Avisos
Lo que cargó otro usuario y te toca a vos: tiradas para recibir, depósitos para controlar, cambios de precio, cobranzas, faltantes, cheques por vencer y diferencias. "Leído" en cada uno o "Marcar todo como leído".

## 11. Sólo auditor
- "Ver como": muestra la pantalla tal como la ve cada operario (lo que cargue queda a nombre del auditor).
- Revisión de cargas: cargas pendientes u observadas (Estado, Desde/Hasta). "Aprobar", "Observar" (con lo que tiene que corregir el operario), anular con motivo, o tildar varias y "Aprobar seleccionadas".
- Carga cierres o datos más viejos que el plazo, ajustes de stock, conceptos y su clasificación, usuarios y parámetros (desde Administración).

## Problemas comunes
- No veo una sección: no está en tu perfil; lo habilita el estudio.
- Si la página te manda a la pantalla de ingreso: la sesión venció; volvé a entrar con tu DNI y contraseña.
- "Demasiados pedidos a la IA. Esperá un minuto": se alcanzó el límite por minuto.
- La IA leyó mal un dato del PDF o del Excel: corregilo antes de confirmar. Si ya está confirmado, anulalo (dentro del plazo) y cargalo de nuevo; si no se puede, es para el auditor (mail al estudio desde este chat).
`;
