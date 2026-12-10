-- IPC INDEC · Nivel general · Región Nacional (base dic-2016 = 100). Fuente: serie_ipc_divisiones.csv, descargada el 10/12/2026.
-- Dic-2025 se calcula desde ene-2026 y su variación publicada (2,9 %); se reemplaza si se carga el índice oficial.
INSERT INTO ipc_mensual(anio, mes, indice, fuente) VALUES
  (2025, 12, 10119.5636, 'INDEC · IPC nivel general Nacional (calculado: ene-26 / 1,029)'),
  (2026, 1, 10413.0309, 'INDEC · IPC nivel general Nacional'),
  (2026, 2, 10714.6255, 'INDEC · IPC nivel general Nacional'),
  (2026, 3, 11077.0608, 'INDEC · IPC nivel general Nacional'),
  (2026, 4, 11363.0904, 'INDEC · IPC nivel general Nacional'),
  (2026, 5, 11607.3937, 'INDEC · IPC nivel general Nacional'),
  (2026, 6, 11826.4103, 'INDEC · IPC nivel general Nacional'),
  (2026, 7, 12076.3937, 'INDEC · IPC nivel general Nacional'),
  (2026, 8, 12276.766, 'INDEC · IPC nivel general Nacional'),
  (2026, 9, 12514.1508, 'INDEC · IPC nivel general Nacional'),
  (2026, 10, 12785.9321, 'INDEC · IPC nivel general Nacional')
ON CONFLICT (anio, mes) DO UPDATE SET indice = EXCLUDED.indice, fuente = EXCLUDED.fuente, actualizado_en = now();
