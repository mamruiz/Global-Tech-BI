/* =====================================================================
   PROYECTO FINAL INTEGRADOR - KODIGO
   Solución analítica de extremo a extremo (SQL Server)
   Autor: Ing. Mario Antonio Magaña Ruiz
   Contenido:
     Fase 0  Base de datos y datos crudos (staging, sintéticos)
     Fase 1  Modelado dimensional (Star Schema)
     Fase 2  ETL (limpieza, estandarización, margen)
     Fase 3  Optimización (antes / después)
     Fase 4  Consultas de KPIs para Power BI
   Ejecutar en orden, de arriba hacia abajo.
   ===================================================================== */

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;
GO

/* ---------------------------------------------------------------------
   FASE 0. BASE DE DATOS Y ESQUEMAS
   --------------------------------------------------------------------- */
IF DB_ID('DM_VentasGlobal') IS NULL
    CREATE DATABASE DM_VentasGlobal;
GO
USE DM_VentasGlobal;
GO
IF SCHEMA_ID('stg') IS NULL EXEC('CREATE SCHEMA stg');  -- zona de aterrizaje (datos crudos)
GO
IF SCHEMA_ID('dw')  IS NULL EXEC('CREATE SCHEMA dw');   -- Data Mart (modelo estrella)
GO

/* ---------------------------------------------------------------------
   FASE 0.1 STAGING: tabla transaccional cruda (todo permisivo, sin FK)
   --------------------------------------------------------------------- */
DROP TABLE IF EXISTS stg.ventas_rechazadas;
DROP TABLE IF EXISTS stg.ventas_raw;

CREATE TABLE stg.ventas_raw (
    id_transaccion  INT           NOT NULL,
    fecha_venta     VARCHAR(20)   NULL,   -- texto: puede venir inválida
    producto_id     INT           NULL,
    producto_nombre VARCHAR(100)  NULL,
    categoria       VARCHAR(50)   NULL,
    cliente_id      INT           NULL,
    cliente_nombre  VARCHAR(100)  NULL,
    ciudad          VARCHAR(50)   NULL,
    pais            VARCHAR(50)   NULL,
    segmento        VARCHAR(30)   NULL,
    canal           VARCHAR(30)   NULL,
    cantidad        INT           NULL,
    precio_unitario DECIMAL(10,2) NULL,
    costo_unitario  DECIMAL(10,2) NULL,
    descuento_pct   DECIMAL(5,2)  NULL
);

CREATE TABLE stg.ventas_rechazadas (
    id_transaccion INT          NOT NULL,
    motivo         VARCHAR(60)  NOT NULL,
    fecha_carga    DATETIME2(0) NOT NULL DEFAULT SYSDATETIME()
);
GO

/* ---------------------------------------------------------------------
   FASE 0.2 DATOS CRUDOS SINTÉTICOS (200,000 transacciones, 2025-2026)
   Suciedad inyectada: nulos, mayúsculas/minúsculas, espacios, fechas
   'N/A' y precios nulos.
   --------------------------------------------------------------------- */
DROP TABLE IF EXISTS #r;

;WITH n AS (
    SELECT TOP (200000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS id
    FROM sys.all_objects a CROSS JOIN sys.all_objects b
)
SELECT id,
       ABS(CHECKSUM(NEWID())) AS rp,    -- producto
       ABS(CHECKSUM(NEWID())) AS rc,    -- cliente
       ABS(CHECKSUM(NEWID())) AS rd,    -- fecha
       ABS(CHECKSUM(NEWID())) AS rq,    -- cantidad
       ABS(CHECKSUM(NEWID())) AS rcan,  -- canal
       ABS(CHECKSUM(NEWID())) % 100 AS n1,  -- ruido fecha
       ABS(CHECKSUM(NEWID())) % 100 AS n2,  -- ruido cantidad
       ABS(CHECKSUM(NEWID())) % 100 AS n3,  -- ruido descuento
       ABS(CHECKSUM(NEWID())) % 100 AS n4,  -- valor descuento
       ABS(CHECKSUM(NEWID())) % 100 AS n5,  -- ruido precio
       ABS(CHECKSUM(NEWID())) % 100 AS n6,  -- ruido canal
       ABS(CHECKSUM(NEWID())) % 100 AS n7,  -- ruido categoría
       ABS(CHECKSUM(NEWID())) % 100 AS n8   -- ruido ciudad
INTO #r
FROM n;

-- INSERT INTO stg.ventas_raw
INSERT INTO stg.ventas_raw
       (id_transaccion, fecha_venta, producto_id, producto_nombre, categoria,
        cliente_id, cliente_nombre, ciudad, pais, segmento, canal,
        cantidad, precio_unitario, costo_unitario, descuento_pct)
SELECT r.id,
       CASE WHEN r.n1 < 1 THEN 'N/A'            
            ELSE CONVERT(VARCHAR(10), DATEADD(DAY, -(r.rd % 699), CAST('2026-11-30' AS DATE)), 23) END,
       x.pid,
       'producto ' + CAST(x.pid AS VARCHAR(5)),
       CASE WHEN r.n7 < 3 THEN NULL
            ELSE CHOOSE(x.pid % 5 + 1, 'electronica', ' hogar ', 'Ropa', 'DEPORTES', 'juguetes') END,
       x.cid,
       ' cliente ' + CAST(x.cid AS VARCHAR(5)),
       CASE WHEN r.n8 < 5 THEN NULL
            ELSE CHOOSE(x.cid % 6 + 1, 'Santa Ana', 'San Salvador', 'SAN MIGUEL ',
                                       'Guatemala', 'Tegucigalpa', 'San Pedro Sula') END,
       CHOOSE(x.cid % 6 + 1, 'el salvador', 'El Salvador', 'EL SALVADOR',
                             'Guatemala', 'honduras', 'Honduras'),
       CHOOSE(x.cid % 3 + 1, 'Corporativo', 'consumidor', 'PYME'),
       CASE WHEN r.n6 < 2 THEN NULL
            ELSE CHOOSE(r.rcan % 4 + 1, 'web', 'TIENDA ', 'app', 'Marketplace') END,
       CASE WHEN r.n2 < 2 THEN NULL ELSE r.rq % 10 + 1 END,
       CASE WHEN r.n5 < 1 THEN NULL ELSE y.precio END,
       CAST(y.precio * (0.55 + (x.pid % 4) * 0.08) AS DECIMAL(10,2)),
       CASE WHEN r.n3 < 30 THEN NULL ELSE CAST((r.n4 % 5) * 0.05 AS DECIMAL(5,2)) END
FROM #r r
CROSS APPLY (SELECT r.rp % 50 + 1 AS pid, r.rc % 2000 + 1 AS cid) x
CROSS APPLY (SELECT CAST(10 + ((x.pid * 37) % 90) AS DECIMAL(10,2)) AS precio) y;

DROP TABLE #r;
GO

/* ---------------------------------------------------------------------
   FASE 1. MODELO ESTRELLA
   Granularidad de la fact: UNA FILA POR TRANSACCIÓN DE VENTA (línea).
   Claves subrogadas (IDENTITY) en dimensiones; la clave natural se
   conserva como atributo único (_nk) para el ETL incremental.
   --------------------------------------------------------------------- */
DROP VIEW IF EXISTS dw.vw_kpi_mes_categoria;
DROP TABLE IF EXISTS dw.fact_ventas;
DROP TABLE IF EXISTS dw.dim_fecha;
DROP TABLE IF EXISTS dw.dim_producto;
DROP TABLE IF EXISTS dw.dim_cliente;
DROP TABLE IF EXISTS dw.dim_canal;
GO

CREATE TABLE dw.dim_fecha (
    sk_fecha      INT          NOT NULL,           -- formato YYYYMMDD
    fecha         DATE         NOT NULL,
    anio          SMALLINT     NOT NULL,
    trimestre     TINYINT      NOT NULL,
    mes           TINYINT      NOT NULL,
    nombre_mes    VARCHAR(12)  NOT NULL,
    dia_semana    VARCHAR(12)  NOT NULL,
    es_fin_semana BIT          NOT NULL,
    CONSTRAINT PK_dim_fecha PRIMARY KEY (sk_fecha),
    CONSTRAINT UQ_dim_fecha_fecha UNIQUE (fecha)
);

CREATE TABLE dw.dim_producto (
    sk_producto INT IDENTITY(1,1) NOT NULL,
    producto_nk INT           NOT NULL,            -- id del sistema origen
    nombre      VARCHAR(100)  NOT NULL,
    categoria   VARCHAR(50)   NOT NULL,
    CONSTRAINT PK_dim_producto PRIMARY KEY (sk_producto),
    CONSTRAINT UQ_dim_producto_nk UNIQUE (producto_nk)
);

CREATE TABLE dw.dim_cliente (
    sk_cliente INT IDENTITY(1,1) NOT NULL,
    cliente_nk INT           NOT NULL,
    nombre     VARCHAR(100)  NOT NULL,
    ciudad     VARCHAR(50)   NOT NULL,
    pais       VARCHAR(50)   NOT NULL,
    segmento   VARCHAR(30)   NOT NULL,
    CONSTRAINT PK_dim_cliente PRIMARY KEY (sk_cliente),
    CONSTRAINT UQ_dim_cliente_nk UNIQUE (cliente_nk)
);

CREATE TABLE dw.dim_canal (
    sk_canal INT IDENTITY(1,1) NOT NULL,
    canal    VARCHAR(30) NOT NULL,
    CONSTRAINT PK_dim_canal PRIMARY KEY (sk_canal),
    CONSTRAINT UQ_dim_canal UNIQUE (canal)
);

CREATE TABLE dw.fact_ventas (
    sk_venta        BIGINT IDENTITY(1,1) NOT NULL,
    id_transaccion  INT           NOT NULL,        -- dimensión degenerada
    sk_fecha        INT           NOT NULL,
    sk_producto     INT           NOT NULL,
    sk_cliente      INT           NOT NULL,
    sk_canal        INT           NOT NULL,
    cantidad        INT           NOT NULL,
    precio_unitario DECIMAL(10,2) NOT NULL,
    costo_unitario  DECIMAL(10,2) NOT NULL,
    descuento_pct   DECIMAL(5,2)  NOT NULL,
    ingreso_bruto   DECIMAL(18,2) NOT NULL,        -- cantidad * precio
    descuento_monto DECIMAL(18,2) NOT NULL,
    ingreso_neto    DECIMAL(18,2) NOT NULL,        -- bruto - descuento
    costo_total     DECIMAL(18,2) NOT NULL,        -- cantidad * costo
    margen          DECIMAL(18,2) NOT NULL,        -- neto - costo_total
    CONSTRAINT PK_fact_ventas PRIMARY KEY (sk_venta),
    CONSTRAINT UQ_fact_ventas_tx UNIQUE (id_transaccion),
    CONSTRAINT FK_fact_fecha    FOREIGN KEY (sk_fecha)    REFERENCES dw.dim_fecha(sk_fecha),
    CONSTRAINT FK_fact_producto FOREIGN KEY (sk_producto) REFERENCES dw.dim_producto(sk_producto),
    CONSTRAINT FK_fact_cliente  FOREIGN KEY (sk_cliente)  REFERENCES dw.dim_cliente(sk_cliente),
    CONSTRAINT FK_fact_canal    FOREIGN KEY (sk_canal)    REFERENCES dw.dim_canal(sk_canal),
    CONSTRAINT CK_fact_cantidad  CHECK (cantidad > 0),
    CONSTRAINT CK_fact_precio    CHECK (precio_unitario > 0 AND costo_unitario >= 0),
    CONSTRAINT CK_fact_descuento CHECK (descuento_pct BETWEEN 0 AND 1)
);
GO

/* ---------------------------------------------------------------------
   FASE 2. ETL
   2.1 Vista de limpieza/estandarización sobre staging
   2.2 Procedimiento de carga (dimensiones -> fact), transaccional
   --------------------------------------------------------------------- */ 
CREATE OR ALTER VIEW stg.vw_ventas_limpia
AS
SELECT
    id_transaccion,
    TRY_CONVERT(DATE, fecha_venta, 23)                      AS fecha,         -- inválidas -> NULL
    producto_id,
    UPPER(NULLIF(LTRIM(RTRIM(producto_nombre)), ''))        AS producto_nombre,
    UPPER(NULLIF(LTRIM(RTRIM(categoria)), ''))              AS categoria,
    cliente_id,
    UPPER(NULLIF(LTRIM(RTRIM(cliente_nombre)), ''))         AS cliente_nombre,
    UPPER(NULLIF(LTRIM(RTRIM(ciudad)), ''))                 AS ciudad,
    UPPER(NULLIF(LTRIM(RTRIM(pais)), ''))                   AS pais,
    UPPER(NULLIF(LTRIM(RTRIM(segmento)), ''))               AS segmento,
    UPPER(NULLIF(LTRIM(RTRIM(canal)), ''))                  AS canal,
    cantidad,
    precio_unitario,
    costo_unitario,
    descuento_pct
FROM stg.ventas_raw;
GO

CREATE OR ALTER PROCEDURE dw.usp_etl_carga
AS
BEGIN
    SET NOCOUNT ON;
     SET XACT_ABORT ON;
    BEGIN TRY
        BEGIN TRAN;

        /* --- 2.0 Calendario (2025-01-01 a 2026-12-31) --------------- */
        IF NOT EXISTS (SELECT 1 FROM dw.dim_fecha)
        BEGIN
            ;WITH f AS (
                SELECT CAST('2025-01-01' AS DATE) AS fecha
                UNION ALL
                SELECT DATEADD(DAY, 1, fecha) FROM f WHERE fecha < '2026-12-31'
            )
            INSERT INTO dw.dim_fecha (sk_fecha, fecha, anio, trimestre, mes, nombre_mes, dia_semana, es_fin_semana)
            SELECT CONVERT(INT, CONVERT(CHAR(8), fecha, 112)),
                   fecha, YEAR(fecha), DATEPART(QUARTER, fecha), MONTH(fecha),
                   CHOOSE(MONTH(fecha), 'Enero','Febrero','Marzo','Abril','Mayo','Junio',
                                        'Julio','Agosto','Septiembre','Octubre','Noviembre','Diciembre'),
                   CHOOSE(DATEDIFF(DAY, '19000101', fecha) % 7 + 1,   -- 1900-01-01 fue lunes
                          'Lunes','Martes','Miércoles','Jueves','Viernes','Sábado','Domingo'),
                   IIF(DATEDIFF(DAY, '19000101', fecha) % 7 + 1 >= 6, 1, 0)
            FROM f
            OPTION (MAXRECURSION 0);
        END;

        /* --- 2.1 Registros rechazados (calidad) ---------------------- */
        TRUNCATE TABLE stg.ventas_rechazadas;
		        
        INSERT INTO stg.ventas_rechazadas (id_transaccion, motivo)
        SELECT s.id_transaccion,
               CASE WHEN s.fecha IS NULL                    THEN 'FECHA INVALIDA'
                    WHEN ISNULL(s.precio_unitario, 0) <= 0  THEN 'PRECIO INVALIDO'
                    WHEN s.producto_id IS NULL              THEN 'PRODUCTO NULO'
                    WHEN s.cliente_id  IS NULL              THEN 'CLIENTE NULO'
                    ELSE 'FECHA FUERA DE CALENDARIO' END
        FROM stg.vw_ventas_limpia s
        WHERE s.fecha IS NULL
           OR ISNULL(s.precio_unitario, 0) <= 0
           OR s.producto_id IS NULL
           OR s.cliente_id  IS NULL
           OR NOT EXISTS (SELECT 1 FROM dw.dim_fecha d WHERE d.fecha = s.fecha);

        /* --- 2.2 Dimensiones (nulos -> 'DESCONOCIDO') ---------------- */
        INSERT INTO dw.dim_producto (producto_nk, nombre, categoria)
        SELECT s.producto_id,
               ISNULL(MAX(s.producto_nombre), 'DESCONOCIDO'),
               ISNULL(MAX(s.categoria), 'DESCONOCIDO')
        FROM stg.vw_ventas_limpia s
        WHERE s.producto_id IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM dw.dim_producto d WHERE d.producto_nk = s.producto_id)
        GROUP BY s.producto_id;

        INSERT INTO dw.dim_cliente (cliente_nk, nombre, ciudad, pais, segmento)
        SELECT s.cliente_id,
               ISNULL(MAX(s.cliente_nombre), 'DESCONOCIDO'),
               ISNULL(MAX(s.ciudad), 'DESCONOCIDA'),
               ISNULL(MAX(s.pais), 'DESCONOCIDO'),
               ISNULL(MAX(s.segmento), 'DESCONOCIDO')
        FROM stg.vw_ventas_limpia s
        WHERE s.cliente_id IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM dw.dim_cliente d WHERE d.cliente_nk = s.cliente_id)
        GROUP BY s.cliente_id;

        INSERT INTO dw.dim_canal (canal)
        SELECT DISTINCT ISNULL(s.canal, 'DESCONOCIDO')
        FROM stg.vw_ventas_limpia s
        WHERE NOT EXISTS (SELECT 1 FROM dw.dim_canal d WHERE d.canal = ISNULL(s.canal, 'DESCONOCIDO'));

        /* --- 2.3 Fact: limpieza + cálculo de margen (CTEs) ----------- */
        -- TRUNCATE TABLE dw.fact_ventas;
        DELETE FROM dw.fact_ventas;

        ;WITH valida AS (                      -- 1) solo filas utilizables
            SELECT * FROM stg.vw_ventas_limpia
            WHERE fecha IS NOT NULL
              AND ISNULL(precio_unitario, 0) > 0
              AND producto_id IS NOT NULL
              AND cliente_id  IS NOT NULL
        ),
        defaults AS (                          -- 2) reglas para nulos
            SELECT id_transaccion, fecha, producto_id, cliente_id,
                   ISNULL(canal, 'DESCONOCIDO')  AS canal,
                   ISNULL(cantidad, 1)           AS cantidad,
                   precio_unitario,
                   ISNULL(costo_unitario, 0)     AS costo_unitario,
                   ISNULL(descuento_pct, 0)      AS descuento_pct
            FROM valida
        ),
        calculo AS (                           -- 3) métricas derivadas
            SELECT *,
                   CAST(cantidad * precio_unitario AS DECIMAL(18,2))                         AS ingreso_bruto,
                   CAST(cantidad * precio_unitario * descuento_pct AS DECIMAL(18,2))         AS descuento_monto,
                   CAST(cantidad * costo_unitario AS DECIMAL(18,2))                          AS costo_total
            FROM defaults
        )
        INSERT INTO dw.fact_ventas
            (id_transaccion, sk_fecha, sk_producto, sk_cliente, sk_canal, cantidad,
             precio_unitario, costo_unitario, descuento_pct,
             ingreso_bruto, descuento_monto, ingreso_neto, costo_total, margen)
        SELECT c.id_transaccion, df.sk_fecha, dp.sk_producto, dc.sk_cliente, dn.sk_canal,
               c.cantidad, c.precio_unitario, c.costo_unitario, c.descuento_pct,
               c.ingreso_bruto, c.descuento_monto,
               c.ingreso_bruto - c.descuento_monto,                      -- ingreso neto
               c.costo_total,
               (c.ingreso_bruto - c.descuento_monto) - c.costo_total     -- MARGEN
        FROM calculo c
        JOIN dw.dim_fecha    df ON df.fecha       = c.fecha
        JOIN dw.dim_producto dp ON dp.producto_nk = c.producto_id
        JOIN dw.dim_cliente  dc ON dc.cliente_nk  = c.cliente_id
        JOIN dw.dim_canal    dn ON dn.canal       = c.canal;

        COMMIT TRAN;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRAN;
        THROW;
    END CATCH;
END;
GO

EXEC dw.usp_etl_carga;
GO

/* --- 2.4 Validación de la carga (conciliación) ----------------------- */
SELECT (SELECT COUNT(*) FROM stg.ventas_raw)          AS filas_origen,
       (SELECT COUNT(*) FROM dw.fact_ventas)          AS filas_fact,
       (SELECT COUNT(*) FROM stg.ventas_rechazadas)   AS filas_rechazadas,
       (SELECT COUNT(*) FROM stg.ventas_raw)
     - (SELECT COUNT(*) FROM dw.fact_ventas)
     - (SELECT COUNT(*) FROM stg.ventas_rechazadas)   AS diferencia_debe_ser_0;

SELECT motivo, COUNT(*) AS filas FROM stg.ventas_rechazadas GROUP BY motivo;
GO

/* ---------------------------------------------------------------------
   FASE 3. OPTIMIZACIÓN (equivalente de EXPLAIN ANALYZE en SQL Server)
   Activar plan de ejecución real: Ctrl+M en SSMS, y ejecutar cada bloque
   por separado. Guardar capturas de: plan, pestaña Messages (IO/TIME).
   Solo en ambiente de pruebas: limpiar caché entre mediciones. */
SET STATISTICS IO ON;
SET STATISTICS TIME ON;

/* 3.0 Consulta analítica de referencia (ventas y margen por mes/categoría) */
-- ===== ANTES: sin índices de apoyo (solo PK clustered) =====
CHECKPOINT; DBCC DROPCLEANBUFFERS; DBCC FREEPROCCACHE;
GO
SELECT d.anio, d.mes, p.categoria,
       SUM(f.ingreso_neto) AS ingreso_neto,
       SUM(f.margen)       AS margen,
       COUNT(*)            AS transacciones
FROM dw.fact_ventas f
JOIN dw.dim_fecha    d ON d.sk_fecha    = f.sk_fecha
JOIN dw.dim_producto p ON p.sk_producto = f.sk_producto
WHERE d.anio = 2026
GROUP BY d.anio, d.mes, p.categoria
ORDER BY d.mes, p.categoria;
GO

/* 3.1 Técnica 1: índice no agrupado cubriente sobre las FK de la fact */
CREATE NONCLUSTERED INDEX IX_fact_ventas_fecha_producto
    ON dw.fact_ventas (sk_fecha, sk_producto)
    INCLUDE (ingreso_neto, margen);
GO
-- ===== DESPUÉS (índice cubriente) =====
CHECKPOINT; DBCC DROPCLEANBUFFERS; DBCC FREEPROCCACHE;
GO
SELECT d.anio, d.mes, p.categoria,
       SUM(f.ingreso_neto) AS ingreso_neto,
       SUM(f.margen)       AS margen,
       COUNT(*)            AS transacciones
FROM dw.fact_ventas f
JOIN dw.dim_fecha    d ON d.sk_fecha    = f.sk_fecha
JOIN dw.dim_producto p ON p.sk_producto = f.sk_producto
WHERE d.anio = 2026
GROUP BY d.anio, d.mes, p.categoria
ORDER BY d.mes, p.categoria;
GO

/* 3.2 Técnica 2: vista indexada (equivalente a vista materializada) */
CREATE OR ALTER VIEW dw.vw_kpi_mes_categoria
WITH SCHEMABINDING
AS
SELECT d.anio, d.mes, p.categoria,
       SUM(f.ingreso_neto) AS ingreso_neto,
       SUM(f.margen)       AS margen,
       SUM(f.cantidad)     AS unidades,
       COUNT_BIG(*)        AS transacciones
FROM dw.fact_ventas f
JOIN dw.dim_fecha    d ON d.sk_fecha    = f.sk_fecha
JOIN dw.dim_producto p ON p.sk_producto = f.sk_producto
GROUP BY d.anio, d.mes, p.categoria;
GO
CREATE UNIQUE CLUSTERED INDEX IX_vw_kpi_mes_categoria
    ON dw.vw_kpi_mes_categoria (anio, mes, categoria);
GO
-- ===== DESPUÉS (vista indexada; NOEXPAND fuerza su uso) =====
CHECKPOINT; DBCC DROPCLEANBUFFERS; DBCC FREEPROCCACHE;
GO
SELECT anio, mes, categoria, ingreso_neto, margen, transacciones
FROM dw.vw_kpi_mes_categoria WITH (NOEXPAND)
WHERE anio = 2026
ORDER BY mes, categoria;
GO

SET STATISTICS IO OFF;
SET STATISTICS TIME OFF;
GO

/* ---------------------------------------------------------------------
   FASE 4. CONSULTAS DE KPIs (validar contra el dashboard de Power BI)
   KPIs: Ingreso Neto | Margen Total | Margen % | Ticket Promedio
   Filtros sugeridos: año, mes, categoría, país/ciudad, canal, segmento
   --------------------------------------------------------------------- */
-- KPIs globales
SELECT SUM(ingreso_neto)                                        AS ingreso_neto,
       SUM(margen)                                              AS margen_total,
       CAST(100.0 * SUM(margen) / NULLIF(SUM(ingreso_neto),0) AS DECIMAL(6,2)) AS margen_pct,
       CAST(SUM(ingreso_neto) * 1.0 / NULLIF(COUNT(*),0) AS DECIMAL(18,2))     AS ticket_promedio
FROM dw.fact_ventas;

-- Tendencia mensual con crecimiento MoM
;WITH mensual AS (
    SELECT d.anio, d.mes, SUM(f.ingreso_neto) AS ingreso_neto, SUM(f.margen) AS margen
    FROM dw.fact_ventas f JOIN dw.dim_fecha d ON d.sk_fecha = f.sk_fecha
    GROUP BY d.anio, d.mes
)
SELECT anio, mes, ingreso_neto, margen,
       CAST(100.0 * (ingreso_neto - LAG(ingreso_neto) OVER (ORDER BY anio, mes))
            / NULLIF(LAG(ingreso_neto) OVER (ORDER BY anio, mes), 0) AS DECIMAL(8,2)) AS crecimiento_mom_pct
FROM mensual
ORDER BY anio, mes;

-- Rentabilidad por categoría y canal
SELECT p.categoria, n.canal,
       SUM(f.ingreso_neto) AS ingreso_neto,
       CAST(100.0 * SUM(f.margen) / NULLIF(SUM(f.ingreso_neto),0) AS DECIMAL(6,2)) AS margen_pct
FROM dw.fact_ventas f
JOIN dw.dim_producto p ON p.sk_producto = f.sk_producto
JOIN dw.dim_canal    n ON n.sk_canal    = f.sk_canal
GROUP BY p.categoria, n.canal
ORDER BY ingreso_neto DESC;

-- Top 10 clientes por margen
SELECT TOP (10) c.nombre, c.ciudad, c.pais, SUM(f.margen) AS margen
FROM dw.fact_ventas f JOIN dw.dim_cliente c ON c.sk_cliente = f.sk_cliente
GROUP BY c.sk_cliente, c.nombre, c.ciudad, c.pais
ORDER BY margen DESC;
GO