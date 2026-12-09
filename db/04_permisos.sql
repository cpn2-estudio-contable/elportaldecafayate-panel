-- CPN² · El Portal de Cafayate · permisos del rol de la API
-- portal_owner es dueño de tablas y funciones. portal_api es el rol con el que se conecta el Worker (DATABASE_URL):
-- no toca tablas, solo ejecuta las funciones que usa la API. Los roles y sus contraseñas se crean en Neon, no acá.

-- Postgres da EXECUTE a PUBLIC por defecto en toda función nueva: se lo sacamos a las nuestras
-- (no a las de pgcrypto, que son de la extensión).
REVOKE EXECUTE ON FUNCTION
  auth_login(text, text, text, text), auth_sesion(text), auth_logout(text),
  auth_cambiar_pass(text, text, text), auth_recuperar_pedir(text), auth_recuperar_confirmar(text, text, text),
  auth_mail_registrar(text, text), auth_mail_confirmar(text, text), auth_blanquear(text, text, text),
  api_datos(integer, integer), mail_mascara(text), mail_valido(text),
  usuario_alta(text, text, text), codigo_6()
FROM PUBLIC;
ALTER DEFAULT PRIVILEGES FOR ROLE portal_owner IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

GRANT USAGE ON SCHEMA public TO portal_api;
GRANT EXECUTE ON FUNCTION
  auth_login(text, text, text, text),
  auth_sesion(text),
  auth_logout(text),
  auth_cambiar_pass(text, text, text),
  auth_recuperar_pedir(text),
  auth_recuperar_confirmar(text, text, text),
  auth_mail_registrar(text, text),
  auth_mail_confirmar(text, text),
  auth_blanquear(text, text, text),
  api_datos(integer, integer),
  mail_mascara(text),
  mail_valido(text)
TO portal_api;
-- usuario_alta y codigo_6 quedan solo para portal_owner (alta manual desde la consola de Neon).
