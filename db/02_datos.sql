-- CPN² · El Portal de Cafayate · tablas de datos del tablero
-- Copia de lo que está en Neon, sin datos. Va después de 01_acceso.sql (movimientos.cargado_por apunta a usuarios).
CREATE TABLE fuentes (
  id serial PRIMARY KEY,
  nombre text UNIQUE NOT NULL            -- Caja Base Emi, Caja Base Refishop, Extracto Bancario...
);
CREATE TABLE movimientos (
  id bigserial PRIMARY KEY,
  fecha date NOT NULL,
  concepto text NOT NULL,
  importe numeric(16,2) NOT NULL,        -- negativo = egreso
  imputacion text,
  categoria text,
  fuente_id int REFERENCES fuentes(id),
  creado_en timestamptz NOT NULL DEFAULT now(),
  cargado_por int REFERENCES usuarios(id)   -- quién lo cargó (módulo del operario)
);
CREATE INDEX movimientos_fecha_idx ON movimientos(fecha);
CREATE INDEX movimientos_categoria_idx ON movimientos(categoria);
CREATE TABLE cashflow_semanal (
  periodo date NOT NULL,                 -- primer día del mes
  orden int NOT NULL,
  concepto text NOT NULL,
  origen text,                           -- Portal / Bancario / ...
  total numeric(16,2),
  semanas numeric(16,2)[] NOT NULL,      -- importes por semana
  PRIMARY KEY (periodo, orden)
);
CREATE TABLE conceptos_mensuales (
  anio int NOT NULL, mes int NOT NULL CHECK (mes BETWEEN 1 AND 12),
  concepto text NOT NULL,
  importe numeric(16,2) NOT NULL,
  PRIMARY KEY (anio, mes, concepto)
);
CREATE TABLE presupuesto (
  anio int NOT NULL, mes int NOT NULL CHECK (mes BETWEEN 1 AND 12),
  tipo text NOT NULL CHECK (tipo IN ('INGRESOS','EGRESOS')),
  importe numeric(16,2) NOT NULL,
  PRIMARY KEY (anio, mes, tipo)
);
CREATE TABLE cobertura_fuentes (          -- serie "src" del tablero
  anio int NOT NULL, mes int NOT NULL,
  fuente text NOT NULL,
  valor numeric(10,2) NOT NULL,
  PRIMARY KEY (anio, mes, fuente)
);
