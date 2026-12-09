# Base de datos · Neon

Proyecto Neon `plain-rain-66895632`, base `portal`, Postgres 17. **La verdad es lo que está en Neon**: estos archivos son una copia
para tener historial y poder rearmar la base. Si se cambia algo allá, se actualiza acá en el mismo cambio.

Orden para una base nueva (como `portal_owner`, con los roles `portal_owner` y `portal_api` ya creados en Neon):

1. `01_acceso.sql`: pgcrypto, roles de la app (operario / administrador / auditor), usuarios, sesiones, códigos y auditoría.
2. `02_datos.sql`: tablas del tablero.
3. `03_funciones.sql`: toda la lógica (login, sesión, contraseñas, mail, datos del tablero).
4. `04_permisos.sql`: qué puede ejecutar `portal_api`.

**No va al repo** (es público): usuarios, DNI, mails, hashes ni datos del cliente. Los usuarios se dan de alta en la consola de Neon:

```sql
SELECT usuario_alta('DNI', 'Nombre', 'operario');   -- o administrador / auditor
```

Quedan con la contraseña inicial 12345, cambio obligatorio en el primer ingreso y mail sin verificar.
