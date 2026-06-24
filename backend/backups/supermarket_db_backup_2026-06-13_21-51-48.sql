--
-- PostgreSQL database dump
--

\restrict t2BwTg0LJCv3PTtUaSG3Knc4mHOEHqLyV0dQEe2l8tElsyKkZypNiAPsDlcSZto

-- Dumped from database version 18.4
-- Dumped by pg_dump version 18.4

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: ai; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA ai;


ALTER SCHEMA ai OWNER TO postgres;

--
-- Name: app; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA app;


ALTER SCHEMA app OWNER TO postgres;

--
-- Name: audit; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA audit;


ALTER SCHEMA audit OWNER TO postgres;

--
-- Name: gov; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA gov;


ALTER SCHEMA gov OWNER TO postgres;

--
-- Name: integ; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA integ;


ALTER SCHEMA integ OWNER TO postgres;

--
-- Name: mon; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA mon;


ALTER SCHEMA mon OWNER TO postgres;

--
-- Name: ops; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA ops;


ALTER SCHEMA ops OWNER TO postgres;

--
-- Name: privacy; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA privacy;


ALTER SCHEMA privacy OWNER TO postgres;

--
-- Name: qa; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA qa;


ALTER SCHEMA qa OWNER TO postgres;

--
-- Name: rpt; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA rpt;


ALTER SCHEMA rpt OWNER TO postgres;

--
-- Name: sec; Type: SCHEMA; Schema: -; Owner: postgres
--

CREATE SCHEMA sec;


ALTER SCHEMA sec OWNER TO postgres;

--
-- Name: pgcrypto; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;


--
-- Name: EXTENSION pgcrypto; Type: COMMENT; Schema: -; Owner: 
--

COMMENT ON EXTENSION pgcrypto IS 'cryptographic functions';


--
-- Name: postgres_fdw; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS postgres_fdw WITH SCHEMA public;


--
-- Name: EXTENSION postgres_fdw; Type: COMMENT; Schema: -; Owner: 
--

COMMENT ON EXTENSION postgres_fdw IS 'foreign-data wrapper for remote PostgreSQL servers';


--
-- Name: fn_alerta_stock_bajo(); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_alerta_stock_bajo() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_producto text;
    v_sucursal text;
BEGIN
    IF NEW.stock_actual <= NEW.stock_minimo THEN
        SELECT nombre INTO v_producto
        FROM app.productos
        WHERE id_producto = NEW.id_producto;

        SELECT nombre INTO v_sucursal
        FROM app.sucursales
        WHERE id_sucursal = NEW.id_sucursal;

        INSERT INTO ai.alertas_negocio(
            tipo,
            descripcion,
            id_sucursal,
            id_producto,
            prioridad
        )
        VALUES (
            'STOCK_BAJO',
            'El producto "' || v_producto || '" tiene stock bajo en la sucursal ' || v_sucursal ||
            '. Stock actual: ' || NEW.stock_actual || ', mínimo: ' || NEW.stock_minimo || '.',
            NEW.id_sucursal,
            NEW.id_producto,
            CASE WHEN NEW.stock_actual = 0 THEN 'ALTA' ELSE 'MEDIA' END
        );
    END IF;

    RETURN NEW;
END;
$$;


ALTER FUNCTION ai.fn_alerta_stock_bajo() OWNER TO postgres;

--
-- Name: fn_calcular_riesgo_login(text, inet, text, integer, text); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_calcular_riesgo_login(p_username text, p_ip inet DEFAULT inet_client_addr(), p_rol text DEFAULT NULL::text, p_id_sucursal integer DEFAULT NULL::integer, p_user_agent text DEFAULT current_setting('application_name'::text, true)) RETURNS TABLE(riesgo numeric, severidad text, factores jsonb)
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_fallos_usuario int;
    v_fallos_ip int;
    v_fuera_horario boolean;
    v_ip_bloqueada boolean;
    v_ip_no_permitida boolean;
    v_ua_nuevo boolean;
    v_riesgo numeric := 0;
BEGIN
    SELECT count(*) INTO v_fallos_usuario
    FROM audit.login_intentos
    WHERE username = p_username
      AND exito = false
      AND fecha >= now() - interval '15 minutes';

    SELECT count(*) INTO v_fallos_ip
    FROM audit.login_intentos
    WHERE ip = p_ip
      AND exito = false
      AND fecha >= now() - interval '15 minutes';

    v_fuera_horario := CASE WHEN p_rol IS NULL THEN false ELSE NOT sec.rol_en_horario_permitido(p_rol) END;
    v_ip_bloqueada := sec.ip_esta_bloqueada(p_ip);
    v_ip_no_permitida := NOT sec.ip_esta_permitida(p_ip, p_rol, p_id_sucursal);

    SELECT NOT EXISTS (
        SELECT 1
        FROM sec.sesiones_activas s
        WHERE s.username = p_username
          AND s.user_agent = p_user_agent
          AND s.estado IN ('ACTIVA','FINALIZADA')
    ) INTO v_ua_nuevo;

    v_riesgo := LEAST(
        100,
        (LEAST(v_fallos_usuario, 5) * 10) +
        (LEAST(v_fallos_ip, 8) * 6) +
        CASE WHEN v_fuera_horario THEN 25 ELSE 0 END +
        CASE WHEN v_ip_bloqueada THEN 100 ELSE 0 END +
        CASE WHEN v_ip_no_permitida THEN 50 ELSE 0 END +
        CASE WHEN v_ua_nuevo AND v_fallos_usuario >= 2 THEN 10 ELSE 0 END
    );

    RETURN QUERY
    SELECT
        v_riesgo::numeric(5,2),
        CASE
            WHEN v_riesgo >= 85 THEN 'CRITICA'
            WHEN v_riesgo >= 65 THEN 'ALTA'
            WHEN v_riesgo >= 35 THEN 'MEDIA'
            ELSE 'BAJA'
        END,
        jsonb_build_object(
            'fallos_usuario_15min', v_fallos_usuario,
            'fallos_ip_15min', v_fallos_ip,
            'fuera_horario', v_fuera_horario,
            'ip_bloqueada', v_ip_bloqueada,
            'ip_no_permitida', v_ip_no_permitida,
            'dispositivo_nuevo', v_ua_nuevo
        );
END;
$$;


ALTER FUNCTION ai.fn_calcular_riesgo_login(p_username text, p_ip inet, p_rol text, p_id_sucursal integer, p_user_agent text) OWNER TO postgres;

--
-- Name: fn_calcular_riesgo_venta_v2(uuid); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_calcular_riesgo_venta_v2(p_id_venta uuid) RETURNS numeric
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'ai', 'app', 'public'
    AS $$
DECLARE
    v record;
    v_promedio numeric;
    v_anulaciones int;
    v_descuento_pct numeric;
    v_fuera_horario boolean;
    v_riesgo numeric := 0;
    v_factores jsonb;
    v_severidad text;
    v_recomendacion text;
BEGIN
    SELECT * INTO v FROM app.ventas WHERE id_venta = p_id_venta;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Venta no encontrada: %', p_id_venta;
    END IF;

    SELECT COALESCE(avg(total), 0) INTO v_promedio
    FROM app.ventas
    WHERE id_sucursal = v.id_sucursal
      AND estado = 'COMPLETADA'
      AND fecha >= now() - interval '30 days'
      AND id_venta <> p_id_venta;

    SELECT count(*) INTO v_anulaciones
    FROM app.ventas
    WHERE id_cajero = v.id_cajero
      AND estado = 'ANULADA'
      AND fecha >= now() - interval '7 days';

    v_descuento_pct := CASE WHEN v.subtotal > 0 THEN round((v.descuento / v.subtotal) * 100, 2) ELSE 0 END;
    v_fuera_horario := ((v.fecha AT TIME ZONE sec.get_config_text('timezone_negocio','America/La_Paz'))::time NOT BETWEEN '06:00'::time AND '23:00'::time);

    v_riesgo := LEAST(
        100,
        CASE WHEN v_promedio > 0 AND v.total > v_promedio * 3 THEN 35 ELSE 0 END +
        CASE WHEN v_descuento_pct >= 20 THEN 30 ELSE 0 END +
        CASE WHEN v_fuera_horario THEN 25 ELSE 0 END +
        CASE WHEN v_anulaciones >= 5 THEN 20 ELSE 0 END +
        CASE WHEN v.total >= 3000 THEN 15 ELSE 0 END
    );

    v_severidad := CASE
        WHEN v_riesgo >= 85 THEN 'CRITICA'
        WHEN v_riesgo >= 65 THEN 'ALTA'
        WHEN v_riesgo >= 35 THEN 'MEDIA'
        ELSE 'BAJA'
    END;

    v_recomendacion := CASE
        WHEN v_riesgo >= 85 THEN 'Bloquear revisión automática: requiere auditoría inmediata.'
        WHEN v_riesgo >= 65 THEN 'Solicitar revisión del gerente o auditor.'
        WHEN v_riesgo >= 35 THEN 'Monitorear comportamiento del cajero y descuentos.'
        ELSE 'Venta dentro de parámetros normales.'
    END;

    v_factores := jsonb_build_object(
        'promedio_sucursal_30d', v_promedio,
        'total_venta', v.total,
        'descuento_pct', v_descuento_pct,
        'fuera_horario', v_fuera_horario,
        'anulaciones_cajero_7d', v_anulaciones,
        'venta_mayor_3000', v.total >= 3000
    );

    INSERT INTO ai.riesgos_venta(id_venta, id_sucursal, id_cajero, riesgo, severidad, factores, recomendacion)
    VALUES (p_id_venta, v.id_sucursal, v.id_cajero, v_riesgo, v_severidad, v_factores, v_recomendacion);

    IF v_riesgo >= 65 THEN
        INSERT INTO ai.alertas_seguridad(severidad, tipo, descripcion, id_sucursal, id_usuario, id_venta)
        VALUES (
            v_severidad,
            'VENTA_SOSPECHOSA_IA',
            'IA detectó venta sospechosa con riesgo ' || v_riesgo::text || '. ' || v_recomendacion,
            v.id_sucursal,
            v.id_cajero,
            v.id_venta
        );
    END IF;

    RETURN v_riesgo;
END;
$$;


ALTER FUNCTION ai.fn_calcular_riesgo_venta_v2(p_id_venta uuid) OWNER TO postgres;

--
-- Name: fn_chatbot_gerencial_resumen(date, date); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_chatbot_gerencial_resumen(p_desde date DEFAULT (CURRENT_DATE - 7), p_hasta date DEFAULT CURRENT_DATE) RETURNS text
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_total numeric;
    v_ventas int;
    v_sucursal text;
    v_producto text;
    v_alertas int;
    v_fraudes int;
BEGIN
    SELECT COALESCE(sum(total),0), count(*)
    INTO v_total, v_ventas
    FROM app.ventas
    WHERE estado = 'COMPLETADA' AND fecha::date BETWEEN p_desde AND p_hasta;

    SELECT s.nombre INTO v_sucursal
    FROM app.ventas v
    JOIN app.sucursales s ON s.id_sucursal = v.id_sucursal
    WHERE v.estado = 'COMPLETADA' AND v.fecha::date BETWEEN p_desde AND p_hasta
    GROUP BY s.nombre
    ORDER BY sum(v.total) DESC
    LIMIT 1;

    SELECT p.nombre INTO v_producto
    FROM app.venta_detalle d
    JOIN app.ventas v ON v.id_venta = d.id_venta
    JOIN app.productos p ON p.id_producto = d.id_producto
    WHERE v.estado = 'COMPLETADA' AND v.fecha::date BETWEEN p_desde AND p_hasta
    GROUP BY p.nombre
    ORDER BY sum(d.cantidad) DESC
    LIMIT 1;

    SELECT count(*) INTO v_alertas
    FROM ai.alertas_seguridad
    WHERE fecha::date BETWEEN p_desde AND p_hasta AND atendida = false;

    SELECT count(*) INTO v_fraudes
    FROM ai.predicciones_modelo
    WHERE fecha::date BETWEEN p_desde AND p_hasta
      AND entidad_tipo = 'VENTA'
      AND nivel IN ('ALTO','CRITICO');

    RETURN format(
        'Resumen IA gerencial del %s al %s: ventas completadas %s, total Bs %s. Sucursal destacada: %s. Producto más vendido: %s. Alertas de seguridad pendientes: %s. Ventas con riesgo alto/crítico: %s.',
        p_desde, p_hasta, v_ventas, COALESCE(v_total,0), COALESCE(v_sucursal,'Sin datos'), COALESCE(v_producto,'Sin datos'), v_alertas, v_fraudes
    );
END;
$$;


ALTER FUNCTION ai.fn_chatbot_gerencial_resumen(p_desde date, p_hasta date) OWNER TO postgres;

--
-- Name: fn_detectar_venta_anomala(uuid); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_detectar_venta_anomala(p_id_venta uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_venta record;
    v_promedio numeric(12,2);
    v_hora int;
BEGIN
    SELECT *
    INTO v_venta
    FROM app.ventas
    WHERE id_venta = p_id_venta;

    IF NOT FOUND THEN
        RETURN;
    END IF;

    SELECT COALESCE(avg(total), 0)
    INTO v_promedio
    FROM app.ventas
    WHERE id_sucursal = v_venta.id_sucursal
      AND id_venta <> p_id_venta
      AND estado = 'COMPLETADA'
      AND fecha >= now() - interval '30 days';

    v_hora := extract(hour from v_venta.fecha)::int;

    IF v_promedio > 0 AND v_venta.total > (v_promedio * 3) AND v_venta.total >= 500 THEN
        INSERT INTO ai.alertas_seguridad(
            severidad,
            tipo,
            descripcion,
            id_sucursal,
            id_usuario,
            id_venta
        )
        VALUES (
            'ALTA',
            'VENTA_ANOMALA_MONTO',
            'Venta con monto muy superior al promedio de la sucursal. Total: ' ||
            v_venta.total || ', promedio: ' || round(v_promedio, 2) || '.',
            v_venta.id_sucursal,
            v_venta.id_cajero,
            v_venta.id_venta
        );
    END IF;

    IF v_hora < 7 OR v_hora > 22 THEN
        INSERT INTO ai.alertas_seguridad(
            severidad,
            tipo,
            descripcion,
            id_sucursal,
            id_usuario,
            id_venta
        )
        VALUES (
            'MEDIA',
            'VENTA_FUERA_DE_HORARIO',
            'Venta registrada fuera del horario normal. Hora: ' || v_hora || ':00.',
            v_venta.id_sucursal,
            v_venta.id_cajero,
            v_venta.id_venta
        );
    END IF;

    IF v_venta.subtotal > 0 AND v_venta.descuento > (v_venta.subtotal * 0.20) THEN
        INSERT INTO ai.alertas_seguridad(
            severidad,
            tipo,
            descripcion,
            id_sucursal,
            id_usuario,
            id_venta
        )
        VALUES (
            'ALTA',
            'DESCUENTO_EXCESIVO',
            'Descuento superior al 20% del subtotal. Subtotal: ' ||
            v_venta.subtotal || ', descuento: ' || v_venta.descuento || '.',
            v_venta.id_sucursal,
            v_venta.id_cajero,
            v_venta.id_venta
        );
    END IF;
END;
$$;


ALTER FUNCTION ai.fn_detectar_venta_anomala(p_id_venta uuid) OWNER TO postgres;

--
-- Name: fn_extraer_features_ventas(date, date); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_extraer_features_ventas(p_desde date DEFAULT (CURRENT_DATE - 30), p_hasta date DEFAULT CURRENT_DATE) RETURNS integer
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_total int;
BEGIN
    WITH ventas_agregadas AS (
        SELECT
            v.id_venta,
            v.id_sucursal,
            v.id_cajero,
            v.fecha,
            extract(hour from v.fecha)::int AS hora,
            extract(isodow from v.fecha)::int AS dia_semana,
            v.total,
            CASE WHEN v.subtotal > 0 THEN round((v.descuento / v.subtotal) * 100, 4) ELSE 0 END AS descuento_pct,
            count(d.id_detalle)::int AS cantidad_items
        FROM app.ventas v
        LEFT JOIN app.venta_detalle d ON d.id_venta = v.id_venta
        WHERE v.fecha::date BETWEEN p_desde AND p_hasta
        GROUP BY v.id_venta, v.id_sucursal, v.id_cajero, v.fecha, v.total, v.subtotal, v.descuento
    ), stats AS (
        SELECT
            id_sucursal,
            avg(total)::numeric(12,2) AS promedio,
            stddev_pop(total)::numeric(12,2) AS desviacion
        FROM app.ventas
        WHERE fecha::date BETWEEN (p_desde - 30) AND p_hasta
        GROUP BY id_sucursal
    )
    INSERT INTO ai.features_venta(
        id_venta, id_sucursal, id_cajero, fecha, hora, dia_semana, total,
        descuento_pct, cantidad_items, promedio_sucursal, desviacion_sucursal,
        zscore_total, fuera_horario, features_json
    )
    SELECT
        va.id_venta,
        va.id_sucursal,
        va.id_cajero,
        va.fecha,
        va.hora,
        va.dia_semana,
        va.total,
        va.descuento_pct,
        va.cantidad_items,
        s.promedio,
        s.desviacion,
        CASE WHEN COALESCE(s.desviacion,0) = 0 THEN 0 ELSE round((va.total - s.promedio) / s.desviacion, 4) END AS zscore_total,
        (va.hora < 6 OR va.hora > 23) AS fuera_horario,
        jsonb_build_object(
            'hora', va.hora,
            'dia_semana', va.dia_semana,
            'total', va.total,
            'descuento_pct', va.descuento_pct,
            'cantidad_items', va.cantidad_items,
            'promedio_sucursal', s.promedio,
            'zscore_total', CASE WHEN COALESCE(s.desviacion,0) = 0 THEN 0 ELSE round((va.total - s.promedio) / s.desviacion, 4) END,
            'fuera_horario', (va.hora < 6 OR va.hora > 23)
        )
    FROM ventas_agregadas va
    LEFT JOIN stats s ON s.id_sucursal = va.id_sucursal
    ON CONFLICT (id_venta) DO UPDATE SET
        fecha = EXCLUDED.fecha,
        hora = EXCLUDED.hora,
        dia_semana = EXCLUDED.dia_semana,
        total = EXCLUDED.total,
        descuento_pct = EXCLUDED.descuento_pct,
        cantidad_items = EXCLUDED.cantidad_items,
        promedio_sucursal = EXCLUDED.promedio_sucursal,
        desviacion_sucursal = EXCLUDED.desviacion_sucursal,
        zscore_total = EXCLUDED.zscore_total,
        fuera_horario = EXCLUDED.fuera_horario,
        features_json = EXCLUDED.features_json,
        created_at = now();

    GET DIAGNOSTICS v_total = ROW_COUNT;
    RETURN v_total;
END;
$$;


ALTER FUNCTION ai.fn_extraer_features_ventas(p_desde date, p_hasta date) OWNER TO postgres;

--
-- Name: fn_generar_alertas_reposicion(); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_generar_alertas_reposicion() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_count int;
BEGIN
    INSERT INTO ai.alertas_negocio(
        tipo,
        descripcion,
        id_sucursal,
        id_producto,
        prioridad
    )
    SELECT
        'REPOSICION_RECOMENDADA',
        'IA recomienda reposición de "' || p.nombre || '" en sucursal ' || s.nombre ||
        '. Stock actual: ' || i.stock_actual || ', mínimo: ' || i.stock_minimo ||
        ', máximo sugerido: ' || i.stock_maximo || '.',
        i.id_sucursal,
        i.id_producto,
        CASE
            WHEN i.stock_actual = 0 THEN 'ALTA'
            WHEN i.stock_actual <= i.stock_minimo THEN 'MEDIA'
            ELSE 'BAJA'
        END
    FROM app.inventario i
    JOIN app.productos p ON p.id_producto = i.id_producto
    JOIN app.sucursales s ON s.id_sucursal = i.id_sucursal
    WHERE i.stock_actual <= i.stock_minimo
      AND p.activo = true;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;


ALTER FUNCTION ai.fn_generar_alertas_reposicion() OWNER TO postgres;

--
-- Name: fn_generar_alertas_reposicion_inteligente(); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_generar_alertas_reposicion_inteligente() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'ai', 'app', 'public'
    AS $$
DECLARE
    r record;
    v_count int := 0;
BEGIN
    FOR r IN SELECT * FROM ai.fn_recomendar_reposicion_inteligente() LOOP
        INSERT INTO ai.alertas_negocio(tipo, descripcion, id_sucursal, id_producto, prioridad)
        VALUES (
            'REPOSICION_INTELIGENTE',
            'IA recomienda reponer ' || r.cantidad_recomendada || ' unidades de ' || r.producto ||
            ' en ' || r.sucursal || '. Motivo: ' || r.motivo,
            r.id_sucursal,
            r.id_producto,
            CASE WHEN r.prioridad = 'CRITICA' THEN 'ALTA' ELSE r.prioridad END
        );
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END;
$$;


ALTER FUNCTION ai.fn_generar_alertas_reposicion_inteligente() OWNER TO postgres;

--
-- Name: fn_generar_prediccion_demanda(integer); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_generar_prediccion_demanda(p_dias integer DEFAULT 30) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_count int;
BEGIN
    DELETE FROM ai.prediccion_demanda
    WHERE fecha_generacion::date = current_date
      AND dias_analizados = p_dias;

    INSERT INTO ai.prediccion_demanda(
        id_sucursal,
        id_producto,
        dias_analizados,
        cantidad_estimada,
        observacion
    )
    SELECT
        v.id_sucursal,
        d.id_producto,
        p_dias,
        round((sum(d.cantidad) / greatest(p_dias, 1)) * 7, 2) AS cantidad_estimada,
        'Estimación de demanda para los próximos 7 días usando promedio móvil simple.'
    FROM app.ventas v
    JOIN app.venta_detalle d ON d.id_venta = v.id_venta
    WHERE v.estado = 'COMPLETADA'
      AND v.fecha >= now() - (p_dias || ' days')::interval
    GROUP BY v.id_sucursal, d.id_producto;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;


ALTER FUNCTION ai.fn_generar_prediccion_demanda(p_dias integer) OWNER TO postgres;

--
-- Name: fn_recomendar_reposicion_inteligente(); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_recomendar_reposicion_inteligente() RETURNS TABLE(id_sucursal integer, sucursal text, id_producto integer, producto text, stock_actual numeric, stock_minimo numeric, venta_promedio_diaria numeric, cantidad_recomendada numeric, prioridad text, motivo text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'ai', 'app', 'public'
    AS $$
BEGIN
    RETURN QUERY
    WITH ventas_30 AS (
        SELECT
            v.id_sucursal,
            d.id_producto,
            COALESCE(sum(d.cantidad) / 30.0, 0) AS promedio_diario
        FROM app.ventas v
        JOIN app.venta_detalle d ON d.id_venta = v.id_venta
        WHERE v.estado = 'COMPLETADA'
          AND v.fecha >= now() - interval '30 days'
        GROUP BY v.id_sucursal, d.id_producto
    )
    SELECT
        i.id_sucursal,
        s.nombre::text AS sucursal,
        i.id_producto,
        p.nombre::text AS producto,
        i.stock_actual,
        i.stock_minimo,
        COALESCE(v.promedio_diario, 0)::numeric(12,2) AS venta_promedio_diaria,
        GREATEST(
            0,
            CEIL((COALESCE(v.promedio_diario, 0) * 14 + i.stock_minimo) - i.stock_actual)
        )::numeric(12,2) AS cantidad_recomendada,
        CASE
            WHEN i.stock_actual = 0 THEN 'CRITICA'
            WHEN i.stock_actual <= i.stock_minimo THEN 'ALTA'
            WHEN i.stock_actual <= i.stock_minimo * 1.5 THEN 'MEDIA'
            ELSE 'BAJA'
        END::text AS prioridad,
        CASE
            WHEN i.stock_actual = 0 THEN 'Sin stock. Reposición inmediata.'
            WHEN i.stock_actual <= i.stock_minimo THEN 'Stock por debajo del mínimo.'
            WHEN COALESCE(v.promedio_diario, 0) * 7 > i.stock_actual THEN 'La demanda proyectada supera el stock semanal.'
            ELSE 'Stock estable.'
        END::text AS motivo
    FROM app.inventario i
    JOIN app.sucursales s ON s.id_sucursal = i.id_sucursal
    JOIN app.productos p ON p.id_producto = i.id_producto
    LEFT JOIN ventas_30 v ON v.id_sucursal = i.id_sucursal AND v.id_producto = i.id_producto
    WHERE i.stock_actual <= i.stock_minimo * 1.5
       OR COALESCE(v.promedio_diario, 0) * 7 > i.stock_actual
    ORDER BY prioridad DESC, cantidad_recomendada DESC;
END;
$$;


ALTER FUNCTION ai.fn_recomendar_reposicion_inteligente() OWNER TO postgres;

--
-- Name: fn_registrar_prediccion_fraude_avanzado(uuid); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_registrar_prediccion_fraude_avanzado(p_id_venta uuid) RETURNS uuid
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_modelo uuid;
    v_score numeric;
    v_nivel text;
    v_exp jsonb;
    v_accion text;
    v_pred uuid;
BEGIN
    SELECT id_modelo INTO v_modelo FROM ai.modelos_ia WHERE nombre = 'SQL Risk Engine - Ventas';

    SELECT s.score, s.nivel, s.explicacion, s.accion_recomendada
    INTO v_score, v_nivel, v_exp, v_accion
    FROM ai.fn_scoring_fraude_avanzado(p_id_venta) s;

    INSERT INTO ai.predicciones_modelo(id_modelo, entidad_tipo, entidad_id, score, nivel, explicacion, accion_recomendada)
    VALUES (v_modelo, 'VENTA', p_id_venta::text, v_score, v_nivel, v_exp, v_accion)
    RETURNING id_prediccion INTO v_pred;

    IF v_nivel IN ('ALTO','CRITICO') THEN
        INSERT INTO ai.alertas_seguridad(tipo, severidad, descripcion, id_venta)
        VALUES (
            'FRAUDE_VENTA_IA_AVANZADA',
            CASE WHEN v_nivel = 'CRITICO' THEN 'CRITICA' ELSE v_nivel END,
            'IA avanzada detectó una venta con riesgo de fraude. Detalle=' ||
            jsonb_build_object('score', v_score, 'explicacion', v_exp, 'accion', v_accion)::text,
            p_id_venta
        );
    END IF;

    RETURN v_pred;
END;
$$;


ALTER FUNCTION ai.fn_registrar_prediccion_fraude_avanzado(p_id_venta uuid) OWNER TO postgres;

--
-- Name: fn_registrar_respuesta_modelo_externo(uuid, jsonb, numeric, text, jsonb); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_registrar_respuesta_modelo_externo(p_id_solicitud uuid, p_respuesta jsonb, p_score numeric DEFAULT NULL::numeric, p_nivel text DEFAULT NULL::text, p_explicacion jsonb DEFAULT '{}'::jsonb) RETURNS uuid
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_resultado uuid;
BEGIN
    INSERT INTO ai.resultados_modelo_externo(id_solicitud, respuesta, score, nivel, explicacion)
    VALUES (p_id_solicitud, p_respuesta, p_score, p_nivel, COALESCE(p_explicacion, '{}'::jsonb))
    RETURNING id_resultado INTO v_resultado;

    UPDATE ai.solicitudes_modelo_externo
    SET estado = 'RESPONDIDO'
    WHERE id_solicitud = p_id_solicitud;

    RETURN v_resultado;
END;
$$;


ALTER FUNCTION ai.fn_registrar_respuesta_modelo_externo(p_id_solicitud uuid, p_respuesta jsonb, p_score numeric, p_nivel text, p_explicacion jsonb) OWNER TO postgres;

--
-- Name: fn_respuesta_defensiva_login(text, uuid, text, integer, inet, text, numeric, text, jsonb, text); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_respuesta_defensiva_login(p_username text, p_id_usuario uuid, p_rol text, p_id_sucursal integer, p_ip inet, p_user_agent text, p_riesgo numeric, p_severidad text, p_factores jsonb, p_motivo text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'ai', 'sec', 'app', 'audit', 'public'
    AS $$
DECLARE
    v_accion text := 'REGISTRAR';
    v_bloqueo_ip int;
    v_bloqueo_user int;
BEGIN
    v_bloqueo_ip := sec.get_config_int('riesgo_login_bloqueo_ip', 85);
    v_bloqueo_user := sec.get_config_int('max_intentos_login', 5);

    IF p_riesgo >= v_bloqueo_ip AND sec.get_config_bool('bloqueo_ip_automatico', true) THEN
        PERFORM sec.bloquear_ip(
            p_ip,
            COALESCE(p_motivo, 'Riesgo crítico detectado por IA'),
            sec.get_config_int('minutos_bloqueo_ip', 30),
            'CRITICA',
            true
        );
        v_accion := 'BLOQUEO_IP_TEMPORAL';
    ELSIF p_riesgo >= sec.get_config_int('riesgo_login_2fa', 55) THEN
        v_accion := 'EXIGIR_2FA_O_CAPTCHA';
    END IF;

    IF p_id_usuario IS NOT NULL AND p_riesgo >= 85 THEN
        UPDATE app.usuarios
        SET bloqueado_hasta = now() + make_interval(mins => sec.get_config_int('minutos_bloqueo_usuario', 15)),
            updated_at = now()
        WHERE id_usuario = p_id_usuario;
        v_accion := v_accion || '+BLOQUEO_USUARIO';
    END IF;

    INSERT INTO ai.riesgos_acceso(username, id_usuario, rol, id_sucursal, ip, user_agent, riesgo, severidad, factores, accion_tomada)
    VALUES (p_username, p_id_usuario, p_rol, p_id_sucursal, p_ip, p_user_agent, p_riesgo, p_severidad, p_factores, v_accion);

    IF p_riesgo >= sec.get_config_int('riesgo_login_alerta', 65) THEN
        INSERT INTO ai.alertas_seguridad(severidad, tipo, descripcion, id_sucursal, id_usuario)
        VALUES (
            p_severidad,
            'ACCESO_SOSPECHOSO',
            'IA detectó intento de acceso sospechoso. Usuario=' || COALESCE(p_username,'?') ||
            ', IP=' || COALESCE(p_ip::text,'?') ||
            ', riesgo=' || p_riesgo::text ||
            ', motivo=' || COALESCE(p_motivo,'No especificado'),
            p_id_sucursal,
            p_id_usuario
        );
    END IF;

    RETURN v_accion;
END;
$$;


ALTER FUNCTION ai.fn_respuesta_defensiva_login(p_username text, p_id_usuario uuid, p_rol text, p_id_sucursal integer, p_ip inet, p_user_agent text, p_riesgo numeric, p_severidad text, p_factores jsonb, p_motivo text) OWNER TO postgres;

--
-- Name: fn_resumen_inteligente_ventas(date, date); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_resumen_inteligente_ventas(p_desde date, p_hasta date) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'ai', 'app', 'rpt', 'public'
    AS $$
DECLARE
    v_total numeric;
    v_ventas int;
    v_sucursal_top text;
    v_producto_top text;
    v_alertas int;
BEGIN
    SELECT COALESCE(sum(total),0), count(*)
    INTO v_total, v_ventas
    FROM app.ventas
    WHERE estado = 'COMPLETADA'
      AND fecha::date BETWEEN p_desde AND p_hasta;

    SELECT s.nombre INTO v_sucursal_top
    FROM app.ventas v
    JOIN app.sucursales s ON s.id_sucursal = v.id_sucursal
    WHERE v.estado = 'COMPLETADA'
      AND v.fecha::date BETWEEN p_desde AND p_hasta
    GROUP BY s.nombre
    ORDER BY sum(v.total) DESC
    LIMIT 1;

    SELECT p.nombre INTO v_producto_top
    FROM app.ventas v
    JOIN app.venta_detalle d ON d.id_venta = v.id_venta
    JOIN app.productos p ON p.id_producto = d.id_producto
    WHERE v.estado = 'COMPLETADA'
      AND v.fecha::date BETWEEN p_desde AND p_hasta
    GROUP BY p.nombre
    ORDER BY sum(d.cantidad) DESC
    LIMIT 1;

    SELECT count(*) INTO v_alertas
    FROM ai.alertas_seguridad
    WHERE fecha::date BETWEEN p_desde AND p_hasta
      AND atendida = false;

    RETURN 'Resumen IA: entre ' || p_desde || ' y ' || p_hasta ||
           ' se registraron ' || v_ventas || ' ventas por un total de Bs ' || COALESCE(v_total,0) ||
           '. La sucursal con mejor rendimiento fue ' || COALESCE(v_sucursal_top, 'sin datos') ||
           '. El producto más vendido fue ' || COALESCE(v_producto_top, 'sin datos') ||
           '. Alertas de seguridad pendientes: ' || v_alertas || '.';
END;
$$;


ALTER FUNCTION ai.fn_resumen_inteligente_ventas(p_desde date, p_hasta date) OWNER TO postgres;

--
-- Name: fn_scoring_fraude_avanzado(uuid); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_scoring_fraude_avanzado(p_id_venta uuid) RETURNS TABLE(score numeric, nivel text, explicacion jsonb, accion_recomendada text)
    LANGUAGE plpgsql
    AS $$
DECLARE
    f ai.features_venta%ROWTYPE;
    v_score numeric := 0;
    v_exp jsonb := '{}'::jsonb;
BEGIN
    SELECT * INTO f FROM ai.features_venta WHERE id_venta = p_id_venta;

    IF NOT FOUND THEN
        PERFORM ai.fn_extraer_features_ventas(current_date - 60, current_date);
        SELECT * INTO f FROM ai.features_venta WHERE id_venta = p_id_venta;
    END IF;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No existen features para la venta %', p_id_venta;
    END IF;

    IF f.zscore_total >= 3 THEN
        v_score := v_score + 35;
        v_exp := v_exp || jsonb_build_object('monto_anomalo', 'Total muy superior al promedio de la sucursal');
    ELSIF f.zscore_total >= 2 THEN
        v_score := v_score + 20;
        v_exp := v_exp || jsonb_build_object('monto_alto', 'Total superior al comportamiento habitual');
    END IF;

    IF f.descuento_pct >= 30 THEN
        v_score := v_score + 35;
        v_exp := v_exp || jsonb_build_object('descuento_critico', f.descuento_pct);
    ELSIF f.descuento_pct >= 20 THEN
        v_score := v_score + 25;
        v_exp := v_exp || jsonb_build_object('descuento_alto', f.descuento_pct);
    ELSIF f.descuento_pct >= 10 THEN
        v_score := v_score + 10;
        v_exp := v_exp || jsonb_build_object('descuento_moderado', f.descuento_pct);
    END IF;

    IF f.fuera_horario THEN
        v_score := v_score + 20;
        v_exp := v_exp || jsonb_build_object('fuera_horario', true);
    END IF;

    IF f.cantidad_items >= 20 THEN
        v_score := v_score + 10;
        v_exp := v_exp || jsonb_build_object('muchos_items', f.cantidad_items);
    END IF;

    v_score := LEAST(100, v_score);

    RETURN QUERY SELECT
        v_score,
        CASE
            WHEN v_score >= 85 THEN 'CRITICO'
            WHEN v_score >= 70 THEN 'ALTO'
            WHEN v_score >= 40 THEN 'MEDIO'
            ELSE 'BAJO'
        END::text,
        v_exp || jsonb_build_object('features', f.features_json),
        CASE
            WHEN v_score >= 85 THEN 'Bloquear revisión de la venta y notificar auditoría.'
            WHEN v_score >= 70 THEN 'Solicitar revisión del gerente o auditor.'
            WHEN v_score >= 40 THEN 'Marcar para revisión preventiva.'
            ELSE 'Sin acción inmediata.'
        END::text;
END;
$$;


ALTER FUNCTION ai.fn_scoring_fraude_avanzado(p_id_venta uuid) OWNER TO postgres;

--
-- Name: fn_solicitar_modelo_externo(text, text, text, jsonb); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_solicitar_modelo_externo(p_nombre_modelo text, p_entidad_tipo text, p_entidad_id text, p_payload jsonb) RETURNS uuid
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_modelo uuid;
    v_solicitud uuid;
BEGIN
    SELECT id_modelo INTO v_modelo
    FROM ai.modelos_ia
    WHERE nombre = p_nombre_modelo AND activo = true;

    IF v_modelo IS NULL THEN
        RAISE EXCEPTION 'Modelo IA no encontrado o inactivo: %', p_nombre_modelo;
    END IF;

    INSERT INTO ai.solicitudes_modelo_externo(id_modelo, entidad_tipo, entidad_id, payload)
    VALUES (v_modelo, p_entidad_tipo, p_entidad_id, p_payload)
    RETURNING id_solicitud INTO v_solicitud;

    RETURN v_solicitud;
END;
$$;


ALTER FUNCTION ai.fn_solicitar_modelo_externo(p_nombre_modelo text, p_entidad_tipo text, p_entidad_id text, p_payload jsonb) OWNER TO postgres;

--
-- Name: fn_trg_login_intrusion(); Type: FUNCTION; Schema: ai; Owner: postgres
--

CREATE FUNCTION ai.fn_trg_login_intrusion() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'ai', 'sec', 'app', 'audit', 'public'
    AS $$
DECLARE
    v_fallos_ip int;
    v_fallos_user int;
BEGIN
    IF NEW.exito = true THEN
        RETURN NEW;
    END IF;

    SELECT count(*) INTO v_fallos_ip
    FROM audit.login_intentos
    WHERE ip = NEW.ip
      AND exito = false
      AND fecha >= now() - interval '10 minutes';

    SELECT count(*) INTO v_fallos_user
    FROM audit.login_intentos
    WHERE username = NEW.username
      AND exito = false
      AND fecha >= now() - interval '10 minutes';

    IF v_fallos_ip >= 10 THEN
        PERFORM sec.bloquear_ip(NEW.ip, 'IA: demasiados intentos fallidos desde la misma IP', 30, 'CRITICA', true);
        INSERT INTO ai.alertas_seguridad(severidad, tipo, descripcion)
        VALUES ('CRITICA', 'FUERZA_BRUTA_IP', 'IA bloqueó temporalmente una IP por demasiados intentos fallidos: ' || COALESCE(NEW.ip::text, '?'));
    ELSIF v_fallos_user >= 5 THEN
        INSERT INTO ai.alertas_seguridad(severidad, tipo, descripcion)
        VALUES ('ALTA', 'FUERZA_BRUTA_USUARIO', 'IA detectó múltiples intentos fallidos contra el usuario: ' || NEW.username);
    END IF;

    RETURN NEW;
END;
$$;


ALTER FUNCTION ai.fn_trg_login_intrusion() OWNER TO postgres;

--
-- Name: anular_venta(uuid, text); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.anular_venta(p_id_venta uuid, p_motivo text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_venta record;
    v_det record;
    v_stock_anterior numeric(12,2);
    v_stock_nuevo numeric(12,2);
BEGIN
    IF sec.current_user_id() IS NULL THEN
        RAISE EXCEPTION 'Debe autenticarse antes de anular ventas.';
    END IF;

    SELECT *
    INTO v_venta
    FROM app.ventas
    WHERE id_venta = p_id_venta
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Venta inexistente.';
    END IF;

    IF v_venta.estado = 'ANULADA' THEN
        RAISE EXCEPTION 'La venta ya fue anulada.';
    END IF;

    IF sec.current_rol() NOT IN ('ADMIN', 'GERENTE_GENERAL', 'CAJERO') THEN
        RAISE EXCEPTION 'Rol no autorizado para anular ventas.';
    END IF;

    IF sec.current_rol() = 'CAJERO'
       AND (v_venta.id_cajero <> sec.current_user_id() OR v_venta.id_sucursal <> sec.current_sucursal_id()) THEN
        RAISE EXCEPTION 'El cajero solo puede anular sus ventas de su sucursal.';
    END IF;

    FOR v_det IN
        SELECT *
        FROM app.venta_detalle
        WHERE id_venta = p_id_venta
    LOOP
        SELECT stock_actual
        INTO v_stock_anterior
        FROM app.inventario
        WHERE id_sucursal = v_venta.id_sucursal
          AND id_producto = v_det.id_producto
        FOR UPDATE;

        v_stock_nuevo := v_stock_anterior + v_det.cantidad;

        UPDATE app.inventario
        SET stock_actual = v_stock_nuevo,
            updated_at = now()
        WHERE id_sucursal = v_venta.id_sucursal
          AND id_producto = v_det.id_producto;

        INSERT INTO app.movimientos_inventario(
            id_sucursal,
            id_producto,
            tipo,
            cantidad,
            stock_anterior,
            stock_nuevo,
            referencia,
            descripcion,
            realizado_por
        )
        VALUES (
            v_venta.id_sucursal,
            v_det.id_producto,
            'DEVOLUCION',
            v_det.cantidad,
            v_stock_anterior,
            v_stock_nuevo,
            p_id_venta::text,
            'Reposición automática por anulación de venta. Motivo: ' || p_motivo,
            sec.current_user_id()
        );
    END LOOP;

    UPDATE app.ventas
    SET estado = 'ANULADA',
        observacion = COALESCE(observacion, '') || ' | ANULADA: ' || p_motivo,
        updated_at = now()
    WHERE id_venta = p_id_venta;

    INSERT INTO ai.alertas_seguridad(
        severidad,
        tipo,
        descripcion,
        id_sucursal,
        id_usuario,
        id_venta
    )
    VALUES (
        'MEDIA',
        'VENTA_ANULADA',
        'Venta anulada. Motivo: ' || p_motivo,
        v_venta.id_sucursal,
        sec.current_user_id(),
        p_id_venta
    );
END;
$$;


ALTER FUNCTION app.anular_venta(p_id_venta uuid, p_motivo text) OWNER TO postgres;

--
-- Name: autenticar(text, text); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.autenticar(p_username text, p_password text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_ok boolean;
BEGIN
    SELECT exito INTO v_ok
    FROM app.autenticar_seguro(p_username, p_password, inet_client_addr(), current_setting('application_name', true), NULL)
    LIMIT 1;

    RETURN COALESCE(v_ok, false);
END;
$$;


ALTER FUNCTION app.autenticar(p_username text, p_password text) OWNER TO postgres;

--
-- Name: autenticar_seguro(text, text, inet, text, text); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.autenticar_seguro(p_username text, p_password text, p_ip inet DEFAULT inet_client_addr(), p_user_agent text DEFAULT current_setting('application_name'::text, true), p_codigo_2fa text DEFAULT NULL::text) RETURNS TABLE(exito boolean, accion text, riesgo numeric, severidad text, mensaje text, id_sesion uuid)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_user record;
    v_r numeric;
    v_s text;
    v_f jsonb;
    v_accion text;
    v_max_intentos int;
    v_min_bloqueo int;
    v_requiere_2fa boolean;
    v_sesion uuid;
BEGIN
    SELECT
        u.id_usuario,
        u.username,
        u.password_hash,
        u.nombre_completo,
        u.id_sucursal,
        u.activo,
        u.intentos_fallidos,
        u.bloqueado_hasta,
        u.requiere_cambio_password,
        u.password_cambiado_en,
        r.nombre AS rol
    INTO v_user
    FROM app.usuarios u
    JOIN app.roles r ON r.id_rol = u.id_rol
    WHERE u.username = p_username;

    IF NOT FOUND THEN
        SELECT fr.riesgo, fr.severidad, fr.factores INTO v_r, v_s, v_f
        FROM ai.fn_calcular_riesgo_login(p_username, p_ip, NULL, NULL, p_user_agent) AS fr;

        INSERT INTO audit.login_intentos(username, exito, motivo, ip, programa)
        VALUES (p_username, false, 'Usuario inexistente', p_ip, p_user_agent);

        PERFORM ai.fn_respuesta_defensiva_login(p_username, NULL, NULL, NULL, p_ip, p_user_agent, v_r, v_s, v_f, 'Usuario inexistente');

        RETURN QUERY SELECT false, 'DENEGADO', v_r, v_s, 'Credenciales inválidas.', NULL::uuid;
        RETURN;
    END IF;

    SELECT fr.riesgo, fr.severidad, fr.factores INTO v_r, v_s, v_f
    FROM ai.fn_calcular_riesgo_login(v_user.username, p_ip, v_user.rol, v_user.id_sucursal, p_user_agent) AS fr;

    IF v_user.activo = false THEN
        INSERT INTO audit.login_intentos(username, exito, motivo, ip, programa)
        VALUES (p_username, false, 'Usuario inactivo', p_ip, p_user_agent);
        PERFORM ai.fn_respuesta_defensiva_login(p_username, v_user.id_usuario, v_user.rol, v_user.id_sucursal, p_ip, p_user_agent, v_r, v_s, v_f, 'Usuario inactivo');
        RETURN QUERY SELECT false, 'DENEGADO', v_r, v_s, 'Usuario inactivo.', NULL::uuid;
        RETURN;
    END IF;

    IF v_user.bloqueado_hasta IS NOT NULL AND v_user.bloqueado_hasta > now() THEN
        INSERT INTO audit.login_intentos(username, exito, motivo, ip, programa)
        VALUES (p_username, false, 'Usuario bloqueado temporalmente', p_ip, p_user_agent);
        PERFORM ai.fn_respuesta_defensiva_login(p_username, v_user.id_usuario, v_user.rol, v_user.id_sucursal, p_ip, p_user_agent, v_r, v_s, v_f, 'Usuario bloqueado temporalmente');
        RETURN QUERY SELECT false, 'BLOQUEADO', v_r, v_s, 'Usuario bloqueado temporalmente.', NULL::uuid;
        RETURN;
    END IF;

    IF sec.ip_esta_permitida(p_ip, v_user.rol, v_user.id_sucursal) = false THEN
        INSERT INTO audit.login_intentos(username, exito, motivo, ip, programa)
        VALUES (p_username, false, 'IP no permitida o bloqueada', p_ip, p_user_agent);
        v_accion := ai.fn_respuesta_defensiva_login(p_username, v_user.id_usuario, v_user.rol, v_user.id_sucursal, p_ip, p_user_agent, 95, 'CRITICA', v_f, 'IP no permitida o bloqueada');
        RETURN QUERY SELECT false, v_accion, 95::numeric, 'CRITICA', 'Acceso bloqueado por política de IP.', NULL::uuid;
        RETURN;
    END IF;

    IF sec.rol_en_horario_permitido(v_user.rol) = false THEN
        INSERT INTO audit.login_intentos(username, exito, motivo, ip, programa)
        VALUES (p_username, false, 'Fuera de horario permitido', p_ip, p_user_agent);
        v_accion := ai.fn_respuesta_defensiva_login(p_username, v_user.id_usuario, v_user.rol, v_user.id_sucursal, p_ip, p_user_agent, GREATEST(v_r, 70), 'ALTA', v_f, 'Fuera de horario permitido');
        RETURN QUERY SELECT false, v_accion, GREATEST(v_r, 70), 'ALTA', 'Acceso fuera de horario permitido.', NULL::uuid;
        RETURN;
    END IF;

    IF sec.verify_password(p_password, v_user.password_hash) = false THEN
        v_max_intentos := sec.get_config_int('max_intentos_login', 5);
        v_min_bloqueo := sec.get_config_int('minutos_bloqueo_usuario', 15);

        UPDATE app.usuarios
        SET intentos_fallidos = intentos_fallidos + 1,
            bloqueado_hasta = CASE
                WHEN intentos_fallidos + 1 >= v_max_intentos THEN now() + make_interval(mins => v_min_bloqueo)
                ELSE bloqueado_hasta
            END,
            updated_at = now()
        WHERE id_usuario = v_user.id_usuario;

        INSERT INTO audit.login_intentos(username, exito, motivo, ip, programa)
        VALUES (p_username, false, 'Contraseña incorrecta', p_ip, p_user_agent);

        v_accion := ai.fn_respuesta_defensiva_login(p_username, v_user.id_usuario, v_user.rol, v_user.id_sucursal, p_ip, p_user_agent, GREATEST(v_r, 40), CASE WHEN GREATEST(v_r,40) >= 65 THEN 'ALTA' ELSE 'MEDIA' END, v_f, 'Contraseña incorrecta');
        RETURN QUERY SELECT false, v_accion, GREATEST(v_r, 40), CASE WHEN GREATEST(v_r,40) >= 65 THEN 'ALTA' ELSE 'MEDIA' END, 'Credenciales inválidas.', NULL::uuid;
        RETURN;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM sec.usuario_mfa m
        WHERE m.id_usuario = v_user.id_usuario AND m.activo = true
    ) INTO v_requiere_2fa;

    IF v_requiere_2fa AND sec.verificar_mfa(v_user.id_usuario, p_codigo_2fa) = false THEN
        INSERT INTO audit.login_intentos(username, exito, motivo, ip, programa)
        VALUES (p_username, false, 'Fallo o ausencia de doble factor', p_ip, p_user_agent);
        v_accion := ai.fn_respuesta_defensiva_login(p_username, v_user.id_usuario, v_user.rol, v_user.id_sucursal, p_ip, p_user_agent, GREATEST(v_r, 60), 'ALTA', v_f, 'Fallo o ausencia de 2FA');
        RETURN QUERY SELECT false, 'REQUIERE_2FA', GREATEST(v_r, 60), 'ALTA', 'Se requiere código de doble factor.', NULL::uuid;
        RETURN;
    END IF;

    UPDATE app.usuarios
    SET intentos_fallidos = 0,
        bloqueado_hasta = NULL,
        last_login_at = now(),
        updated_at = now()
    WHERE id_usuario = v_user.id_usuario;

    v_sesion := sec.iniciar_contexto_peticion(v_user.id_usuario, v_user.username, v_user.rol, v_user.id_sucursal, p_ip, p_user_agent);

    INSERT INTO audit.login_intentos(username, exito, motivo, ip, programa)
    VALUES (p_username, true, 'Login correcto con controles empresariales', p_ip, p_user_agent);

    INSERT INTO ai.riesgos_acceso(username, id_usuario, rol, id_sucursal, ip, user_agent, riesgo, severidad, factores, accion_tomada)
    VALUES (p_username, v_user.id_usuario, v_user.rol, v_user.id_sucursal, p_ip, p_user_agent, v_r, v_s, v_f, 'LOGIN_PERMITIDO');

    RETURN QUERY SELECT true, 'PERMITIDO', v_r, v_s, 'Login correcto.', v_sesion;
END;
$$;


ALTER FUNCTION app.autenticar_seguro(p_username text, p_password text, p_ip inet, p_user_agent text, p_codigo_2fa text) OWNER TO postgres;

--
-- Name: cambiar_password(text, text, text); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.cambiar_password(p_username text, p_password_actual text, p_password_nueva text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'public'
    AS $$
DECLARE
    v_user app.usuarios%ROWTYPE;
    v_hist int;
    v_hash text;
    v_no_repetir int;
BEGIN
    SELECT * INTO v_user FROM app.usuarios WHERE username = p_username;
    IF NOT FOUND THEN
        RETURN false;
    END IF;

    IF sec.verify_password(p_password_actual, v_user.password_hash) = false THEN
        INSERT INTO audit.eventos(usuario_app, rol_app, esquema, tabla, operacion, fila_pk, observacion)
        VALUES (p_username, 'DESCONOCIDO', 'app', 'usuarios', 'PASSWORD_CHANGE_DENIED', v_user.id_usuario::text, 'Contraseña actual incorrecta');
        RETURN false;
    END IF;

    IF sec.password_es_fuerte(p_password_nueva) = false THEN
        RAISE EXCEPTION 'La nueva contraseña no cumple la política de seguridad.';
    END IF;

    SELECT historial_no_repetir INTO v_no_repetir FROM sec.politica_password WHERE id_politica = 1;

    SELECT count(*) INTO v_hist
    FROM (
        SELECT password_hash
        FROM sec.password_historial
        WHERE id_usuario = v_user.id_usuario
        ORDER BY creado_en DESC
        LIMIT v_no_repetir
    ) h
    WHERE sec.verify_password(p_password_nueva, h.password_hash);

    IF v_hist > 0 OR sec.verify_password(p_password_nueva, v_user.password_hash) THEN
        RAISE EXCEPTION 'La nueva contraseña no puede repetir contraseñas recientes.';
    END IF;

    INSERT INTO sec.password_historial(id_usuario, password_hash)
    VALUES (v_user.id_usuario, v_user.password_hash);

    v_hash := sec.hash_password(p_password_nueva);

    UPDATE app.usuarios
    SET password_hash = v_hash,
        password_cambiado_en = now(),
        requiere_cambio_password = false,
        updated_at = now()
    WHERE id_usuario = v_user.id_usuario;

    RETURN true;
END;
$$;


ALTER FUNCTION app.cambiar_password(p_username text, p_password_actual text, p_password_nueva text) OWNER TO postgres;

--
-- Name: crear_cliente_seguro(text, text, text, text, text); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.crear_cliente_seguro(p_nombres text, p_apellidos text, p_ci text, p_email text, p_telefono text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_id_cliente uuid := gen_random_uuid();
    v_id_sucursal int;
BEGIN
    IF sec.current_user_id() IS NULL THEN
        RAISE EXCEPTION 'Debe autenticarse antes de crear clientes.';
    END IF;

    IF sec.current_rol() NOT IN ('ADMIN', 'GERENTE_GENERAL', 'CAJERO') THEN
        RAISE EXCEPTION 'Rol no autorizado para crear clientes.';
    END IF;

    v_id_sucursal := sec.current_sucursal_id();

    IF v_id_sucursal IS NULL AND sec.current_rol() IN ('ADMIN', 'GERENTE_GENERAL') THEN
        v_id_sucursal := 1;
    END IF;

    INSERT INTO app.clientes(
        id_cliente,
        nombres,
        apellidos,
        ci_enc,
        email_enc,
        telefono_enc,
        id_sucursal_registro,
        creado_por
    )
    VALUES (
        v_id_cliente,
        p_nombres,
        p_apellidos,
        sec.encrypt_text(p_ci),
        sec.encrypt_text(lower(p_email)),
        sec.encrypt_text(p_telefono),
        v_id_sucursal,
        sec.current_user_id()
    );

    RETURN v_id_cliente;
END;
$$;


ALTER FUNCTION app.crear_cliente_seguro(p_nombres text, p_apellidos text, p_ci text, p_email text, p_telefono text) OWNER TO postgres;

--
-- Name: fn_set_updated_at(); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.fn_set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;


ALTER FUNCTION app.fn_set_updated_at() OWNER TO postgres;

--
-- Name: fn_venta_detalle_after(); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.fn_venta_detalle_after() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_sucursal int;
    v_stock_anterior numeric(12,2);
    v_stock_nuevo numeric(12,2);
    v_cajero uuid;
BEGIN
    SELECT id_sucursal, id_cajero
    INTO v_sucursal, v_cajero
    FROM app.ventas
    WHERE id_venta = NEW.id_venta;

    SELECT stock_actual
    INTO v_stock_anterior
    FROM app.inventario
    WHERE id_sucursal = v_sucursal
      AND id_producto = NEW.id_producto
    FOR UPDATE;

    v_stock_nuevo := v_stock_anterior - NEW.cantidad;

    UPDATE app.inventario
    SET stock_actual = v_stock_nuevo,
        updated_at = now()
    WHERE id_sucursal = v_sucursal
      AND id_producto = NEW.id_producto;

    INSERT INTO app.movimientos_inventario(
        id_sucursal,
        id_producto,
        tipo,
        cantidad,
        stock_anterior,
        stock_nuevo,
        referencia,
        descripcion,
        realizado_por
    )
    VALUES (
        v_sucursal,
        NEW.id_producto,
        'VENTA',
        NEW.cantidad,
        v_stock_anterior,
        v_stock_nuevo,
        NEW.id_venta::text,
        'Salida automática por venta',
        v_cajero
    );

    RETURN NEW;
END;
$$;


ALTER FUNCTION app.fn_venta_detalle_after() OWNER TO postgres;

--
-- Name: fn_venta_detalle_before(); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.fn_venta_detalle_before() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_sucursal int;
    v_precio numeric(12,2);
    v_stock numeric(12,2);
BEGIN
    SELECT id_sucursal
    INTO v_sucursal
    FROM app.ventas
    WHERE id_venta = NEW.id_venta
      AND estado <> 'ANULADA';

    IF v_sucursal IS NULL THEN
        RAISE EXCEPTION 'La venta no existe o está anulada.';
    END IF;

    SELECT precio_venta
    INTO v_precio
    FROM app.productos
    WHERE id_producto = NEW.id_producto
      AND activo = true;

    IF v_precio IS NULL THEN
        RAISE EXCEPTION 'Producto inexistente o inactivo.';
    END IF;

    SELECT stock_actual
    INTO v_stock
    FROM app.inventario
    WHERE id_sucursal = v_sucursal
      AND id_producto = NEW.id_producto
    FOR UPDATE;

    IF v_stock IS NULL THEN
        RAISE EXCEPTION 'El producto no tiene inventario registrado en esta sucursal.';
    END IF;

    IF v_stock < NEW.cantidad THEN
        RAISE EXCEPTION 'Stock insuficiente. Stock actual: %, cantidad solicitada: %', v_stock, NEW.cantidad;
    END IF;

    NEW.precio_unitario := v_precio;
    NEW.subtotal := round(NEW.cantidad * NEW.precio_unitario, 2);

    RETURN NEW;
END;
$$;


ALTER FUNCTION app.fn_venta_detalle_before() OWNER TO postgres;

--
-- Name: registrar_movimiento_manual(integer, integer, text, numeric, text); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.registrar_movimiento_manual(p_id_sucursal integer, p_id_producto integer, p_tipo text, p_cantidad numeric, p_descripcion text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_rol text;
    v_stock_anterior numeric(12,2);
    v_stock_nuevo numeric(12,2);
BEGIN
    v_rol := sec.current_rol();

    IF sec.current_user_id() IS NULL THEN
        RAISE EXCEPTION 'Debe autenticarse antes de modificar inventario.';
    END IF;

    IF v_rol NOT IN ('ADMIN', 'GERENTE_GENERAL', 'ALMACENERO') THEN
        RAISE EXCEPTION 'Rol no autorizado para modificar inventario.';
    END IF;

    IF v_rol = 'ALMACENERO' AND sec.current_sucursal_id() <> p_id_sucursal THEN
        RAISE EXCEPTION 'El almacenero solo puede modificar inventario de su sucursal.';
    END IF;

    SELECT stock_actual
    INTO v_stock_anterior
    FROM app.inventario
    WHERE id_sucursal = p_id_sucursal
      AND id_producto = p_id_producto
    FOR UPDATE;

    IF v_stock_anterior IS NULL THEN
        RAISE EXCEPTION 'Inventario inexistente para la sucursal/producto.';
    END IF;

    IF upper(p_tipo) = 'ENTRADA' THEN
        v_stock_nuevo := v_stock_anterior + p_cantidad;
    ELSIF upper(p_tipo) = 'SALIDA' THEN
        v_stock_nuevo := v_stock_anterior - p_cantidad;
    ELSIF upper(p_tipo) = 'AJUSTE' THEN
        v_stock_nuevo := p_cantidad;
    ELSE
        RAISE EXCEPTION 'Tipo de movimiento inválido. Usa ENTRADA, SALIDA o AJUSTE.';
    END IF;

    IF v_stock_nuevo < 0 THEN
        RAISE EXCEPTION 'El stock no puede quedar negativo.';
    END IF;

    UPDATE app.inventario
    SET stock_actual = v_stock_nuevo,
        updated_at = now()
    WHERE id_sucursal = p_id_sucursal
      AND id_producto = p_id_producto;

    INSERT INTO app.movimientos_inventario(
        id_sucursal,
        id_producto,
        tipo,
        cantidad,
        stock_anterior,
        stock_nuevo,
        referencia,
        descripcion,
        realizado_por
    )
    VALUES (
        p_id_sucursal,
        p_id_producto,
        upper(p_tipo),
        p_cantidad,
        v_stock_anterior,
        v_stock_nuevo,
        'MOVIMIENTO_MANUAL',
        p_descripcion,
        sec.current_user_id()
    );
END;
$$;


ALTER FUNCTION app.registrar_movimiento_manual(p_id_sucursal integer, p_id_producto integer, p_tipo text, p_cantidad numeric, p_descripcion text) OWNER TO postgres;

--
-- Name: registrar_venta(integer, uuid, text, numeric, jsonb); Type: FUNCTION; Schema: app; Owner: postgres
--

CREATE FUNCTION app.registrar_venta(p_id_caja integer, p_id_cliente uuid, p_metodo_pago text, p_descuento numeric, p_items jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'ai', 'public'
    AS $$
DECLARE
    v_id_venta uuid := gen_random_uuid();
    v_id_sucursal int;
    v_id_usuario uuid;
    v_rol text;
    v_item jsonb;
    v_id_producto int;
    v_cantidad numeric(12,2);
    v_subtotal numeric(12,2);
    v_descuento numeric(12,2);
    v_total numeric(12,2);
BEGIN
    v_id_usuario := sec.current_user_id();
    v_rol := sec.current_rol();

    IF v_id_usuario IS NULL THEN
        RAISE EXCEPTION 'Debe autenticarse con app.autenticar antes de registrar una venta.';
    END IF;

    IF v_rol NOT IN ('ADMIN', 'GERENTE_GENERAL', 'CAJERO') THEN
        RAISE EXCEPTION 'Rol no autorizado para registrar ventas: %', v_rol;
    END IF;

    SELECT id_sucursal
    INTO v_id_sucursal
    FROM app.cajas
    WHERE id_caja = p_id_caja
      AND activo = true;

    IF v_id_sucursal IS NULL THEN
        RAISE EXCEPTION 'Caja inexistente o inactiva.';
    END IF;

    IF v_rol = 'CAJERO' AND sec.current_sucursal_id() <> v_id_sucursal THEN
        RAISE EXCEPTION 'El cajero solo puede vender en su propia sucursal.';
    END IF;

    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'La venta debe tener al menos un producto.';
    END IF;

    INSERT INTO app.ventas(
        id_venta,
        id_sucursal,
        id_caja,
        id_cliente,
        id_cajero,
        metodo_pago,
        descuento,
        estado
    )
    VALUES (
        v_id_venta,
        v_id_sucursal,
        p_id_caja,
        p_id_cliente,
        v_id_usuario,
        upper(p_metodo_pago),
        COALESCE(p_descuento, 0),
        'COMPLETADA'
    );

    FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
    LOOP
        v_id_producto := (v_item ->> 'id_producto')::int;
        v_cantidad := (v_item ->> 'cantidad')::numeric;

        INSERT INTO app.venta_detalle(
            id_venta,
            id_producto,
            cantidad
        )
        VALUES (
            v_id_venta,
            v_id_producto,
            v_cantidad
        );
    END LOOP;

    SELECT COALESCE(sum(subtotal), 0)
    INTO v_subtotal
    FROM app.venta_detalle
    WHERE id_venta = v_id_venta;

    v_descuento := LEAST(COALESCE(p_descuento, 0), v_subtotal);
    v_total := v_subtotal - v_descuento;

    UPDATE app.ventas
    SET subtotal = round(v_subtotal, 2),
        descuento = round(v_descuento, 2),
        impuesto = round(v_total * 0.13, 2),
        total = round(v_total, 2),
        updated_at = now()
    WHERE id_venta = v_id_venta;

    PERFORM ai.fn_detectar_venta_anomala(v_id_venta);

    RETURN v_id_venta;
END;
$$;


ALTER FUNCTION app.registrar_venta(p_id_caja integer, p_id_cliente uuid, p_metodo_pago text, p_descuento numeric, p_items jsonb) OWNER TO postgres;

--
-- Name: fn_auditar_cambios(); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.fn_auditar_cambios() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'audit', 'public'
    AS $$
DECLARE
    v_old jsonb;
    v_new jsonb;
    v_pk text;
    v_hash_anterior text;
    v_hash_evento text;
    v_fecha timestamptz;
    v_ip inet;
    v_criticidad text;
BEGIN
    IF TG_OP = 'INSERT' THEN
        v_new := audit.fn_sanitizar_jsonb(to_jsonb(NEW));
        v_old := NULL;
    ELSIF TG_OP = 'UPDATE' THEN
        v_new := audit.fn_sanitizar_jsonb(to_jsonb(NEW));
        v_old := audit.fn_sanitizar_jsonb(to_jsonb(OLD));
    ELSE
        v_new := NULL;
        v_old := audit.fn_sanitizar_jsonb(to_jsonb(OLD));
    END IF;

    v_pk := COALESCE(
        v_new ->> 'id', v_old ->> 'id',
        v_new ->> 'id_usuario', v_old ->> 'id_usuario',
        v_new ->> 'id_cliente', v_old ->> 'id_cliente',
        v_new ->> 'id_venta', v_old ->> 'id_venta',
        v_new ->> 'id_producto', v_old ->> 'id_producto',
        v_new ->> 'id_sucursal', v_old ->> 'id_sucursal',
        v_new ->> 'id_movimiento', v_old ->> 'id_movimiento'
    );

    v_fecha := now();
    v_ip := inet_client_addr();
    v_criticidad := CASE
        WHEN TG_TABLE_SCHEMA = 'app' AND TG_TABLE_NAME IN ('usuarios','ventas','movimientos_inventario') THEN 'ALTA'
        WHEN TG_OP IN ('DELETE','UPDATE') THEN 'ALTA'
        ELSE 'NORMAL'
    END;

    SELECT e.hash_evento INTO v_hash_anterior
    FROM audit.eventos e
    WHERE e.hash_evento IS NOT NULL
    ORDER BY e.id_evento DESC
    LIMIT 1;

    v_hash_evento := audit.fn_calcular_hash_evento(
        v_hash_anterior,
        v_fecha,
        sec.current_username(),
        sec.current_rol(),
        sec.current_sucursal_id(),
        TG_TABLE_SCHEMA,
        TG_TABLE_NAME,
        TG_OP,
        v_pk,
        v_old,
        v_new,
        v_ip
    );

    INSERT INTO audit.eventos(
        fecha, usuario_app, rol_app, sucursal_app,
        esquema, tabla, operacion, fila_pk,
        datos_antes, datos_despues, ip,
        hash_anterior, hash_evento, criticidad
    )
    VALUES (
        v_fecha,
        sec.current_username(),
        sec.current_rol(),
        sec.current_sucursal_id(),
        TG_TABLE_SCHEMA,
        TG_TABLE_NAME,
        TG_OP,
        v_pk,
        v_old,
        v_new,
        v_ip,
        v_hash_anterior,
        v_hash_evento,
        v_criticidad
    );

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION audit.fn_auditar_cambios() OWNER TO postgres;

--
-- Name: fn_bloquear_modificacion_auditoria(); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.fn_bloquear_modificacion_auditoria() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    RAISE EXCEPTION 'Los registros de auditoría son inmutables: no se permite UPDATE ni DELETE.';
END;
$$;


ALTER FUNCTION audit.fn_bloquear_modificacion_auditoria() OWNER TO postgres;

--
-- Name: fn_calcular_hash_evento(text, timestamp with time zone, text, text, integer, text, text, text, text, jsonb, jsonb, inet); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.fn_calcular_hash_evento(p_hash_anterior text, p_fecha timestamp with time zone, p_usuario_app text, p_rol_app text, p_sucursal_app integer, p_esquema text, p_tabla text, p_operacion text, p_fila_pk text, p_datos_antes jsonb, p_datos_despues jsonb, p_ip inet) RETURNS text
    LANGUAGE sql STABLE
    AS $$
    SELECT encode(
        digest(
            COALESCE(p_hash_anterior, 'GENESIS') || '|' ||
            COALESCE(p_fecha::text, '') || '|' ||
            COALESCE(p_usuario_app, '') || '|' ||
            COALESCE(p_rol_app, '') || '|' ||
            COALESCE(p_sucursal_app::text, '') || '|' ||
            COALESCE(p_esquema, '') || '|' ||
            COALESCE(p_tabla, '') || '|' ||
            COALESCE(p_operacion, '') || '|' ||
            COALESCE(p_fila_pk, '') || '|' ||
            COALESCE(p_datos_antes::text, '') || '|' ||
            COALESCE(p_datos_despues::text, '') || '|' ||
            COALESCE(p_ip::text, ''),
            'sha256'
        ),
        'hex'
    );
$$;


ALTER FUNCTION audit.fn_calcular_hash_evento(p_hash_anterior text, p_fecha timestamp with time zone, p_usuario_app text, p_rol_app text, p_sucursal_app integer, p_esquema text, p_tabla text, p_operacion text, p_fila_pk text, p_datos_antes jsonb, p_datos_despues jsonb, p_ip inet) OWNER TO postgres;

--
-- Name: fn_eventos_hash_before_insert(); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.fn_eventos_hash_before_insert() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_hash_anterior text;
BEGIN
    IF NEW.hash_evento IS NOT NULL THEN
        RETURN NEW;
    END IF;

    SELECT e.hash_evento INTO v_hash_anterior
    FROM audit.eventos e
    WHERE e.hash_evento IS NOT NULL
    ORDER BY e.id_evento DESC
    LIMIT 1;

    NEW.hash_anterior := v_hash_anterior;
    NEW.hash_evento := audit.fn_calcular_hash_evento(
        v_hash_anterior,
        NEW.fecha,
        NEW.usuario_app,
        NEW.rol_app,
        NEW.sucursal_app,
        NEW.esquema,
        NEW.tabla,
        NEW.operacion,
        NEW.fila_pk,
        NEW.datos_antes,
        NEW.datos_despues,
        NEW.ip
    );

    RETURN NEW;
END;
$$;


ALTER FUNCTION audit.fn_eventos_hash_before_insert() OWNER TO postgres;

--
-- Name: fn_sanitizar_jsonb(jsonb); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.fn_sanitizar_jsonb(p_data jsonb) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    AS $$
    SELECT CASE
        WHEN p_data IS NULL THEN NULL
        ELSE p_data
            - 'password_hash'
            - 'email_enc'
            - 'telefono_enc'
            - 'ci_enc'
            - 'secreto_enc'
            - 'codigo_hash'
    END;
$$;


ALTER FUNCTION audit.fn_sanitizar_jsonb(p_data jsonb) OWNER TO postgres;

--
-- Name: verificar_integridad_cadena(); Type: FUNCTION; Schema: audit; Owner: postgres
--

CREATE FUNCTION audit.verificar_integridad_cadena() RETURNS TABLE(id_evento bigint, valido boolean, hash_guardado text, hash_recalculado text)
    LANGUAGE plpgsql
    AS $$
BEGIN
    RETURN QUERY
    WITH eventos_ordenados AS (
        SELECT
            e.id_evento AS evento_id,
            e.hash_evento::text AS hash_guardado_valor,
            audit.fn_calcular_hash_evento(
                e.hash_anterior,
                e.fecha,
                e.usuario_app,
                e.rol_app,
                e.sucursal_app,
                e.esquema,
                e.tabla,
                e.operacion,
                e.fila_pk,
                e.datos_antes,
                e.datos_despues,
                e.ip
            )::text AS hash_calc
        FROM audit.eventos e
    )
    SELECT
        eo.evento_id AS id_evento,
        (eo.hash_guardado_valor = eo.hash_calc) AS valido,
        eo.hash_guardado_valor AS hash_guardado,
        eo.hash_calc AS hash_recalculado
    FROM eventos_ordenados eo
    ORDER BY eo.evento_id;
END;
$$;


ALTER FUNCTION audit.verificar_integridad_cadena() OWNER TO postgres;

--
-- Name: fn_resumen_postura_seguridad(); Type: FUNCTION; Schema: gov; Owner: postgres
--

CREATE FUNCTION gov.fn_resumen_postura_seguridad() RETURNS TABLE(categoria text, total_controles integer, implementados integer, pendientes integer, criticidad_maxima text, porcentaje_avance numeric)
    LANGUAGE sql STABLE
    AS $$
    SELECT
        categoria::text,
        count(*)::int AS total_controles,
        count(*) FILTER (WHERE estado = 'IMPLEMENTADO')::int AS implementados,
        count(*) FILTER (WHERE estado <> 'IMPLEMENTADO')::int AS pendientes,
        CASE
            WHEN bool_or(nivel_criticidad = 'CRITICO') THEN 'CRITICO'
            WHEN bool_or(nivel_criticidad = 'ALTO') THEN 'ALTO'
            WHEN bool_or(nivel_criticidad = 'MEDIO') THEN 'MEDIO'
            ELSE 'BAJO'
        END AS criticidad_maxima,
        round((count(*) FILTER (WHERE estado = 'IMPLEMENTADO')::numeric / NULLIF(count(*),0)) * 100, 2) AS porcentaje_avance
    FROM gov.controles_seguridad
    GROUP BY categoria
    ORDER BY categoria;
$$;


ALTER FUNCTION gov.fn_resumen_postura_seguridad() OWNER TO postgres;

--
-- Name: plantilla_postgres_fdw(text, text, text, integer, text, text); Type: FUNCTION; Schema: integ; Owner: postgres
--

CREATE FUNCTION integ.plantilla_postgres_fdw(p_server_name text, p_host text, p_dbname text, p_port integer DEFAULT 5432, p_remote_schema text DEFAULT 'public'::text, p_local_schema text DEFAULT 'integ'::text) RETURNS text
    LANGUAGE plpgsql STABLE
    AS $_$
BEGIN
    RETURN format($fmt$
-- Plantilla segura para tabla federada PostgreSQL.
-- No guardes contraseñas reales dentro del script final.
CREATE SERVER %I
FOREIGN DATA WRAPPER postgres_fdw
OPTIONS (host %L, dbname %L, port %L, sslmode 'require');

CREATE USER MAPPING FOR sm_backend
SERVER %I
OPTIONS (user 'usuario_fdw', password 'USAR_GESTOR_DE_SECRETOS');

IMPORT FOREIGN SCHEMA %I
FROM SERVER %I
INTO %I;
$fmt$, p_server_name, p_host, p_dbname, p_port::text, p_server_name, p_remote_schema, p_server_name, p_local_schema);
END;
$_$;


ALTER FUNCTION integ.plantilla_postgres_fdw(p_server_name text, p_host text, p_dbname text, p_port integer, p_remote_schema text, p_local_schema text) OWNER TO postgres;

--
-- Name: fn_capturar_metricas_basicas(); Type: FUNCTION; Schema: mon; Owner: postgres
--

CREATE FUNCTION mon.fn_capturar_metricas_basicas() RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_db oid;
    v_conexiones numeric;
    v_deadlocks numeric;
    v_cache_hit numeric;
    v_logins_fallidos numeric;
    v_ips_bloqueadas numeric;
BEGIN
    SELECT oid INTO v_db FROM pg_database WHERE datname = current_database();

    SELECT count(*)::numeric INTO v_conexiones
    FROM pg_stat_activity
    WHERE datname = current_database();

    SELECT deadlocks::numeric INTO v_deadlocks
    FROM pg_stat_database
    WHERE datid = v_db;

    SELECT CASE WHEN (blks_hit + blks_read) = 0 THEN 100
                ELSE round((blks_hit::numeric / NULLIF(blks_hit + blks_read,0)) * 100, 2)
           END
    INTO v_cache_hit
    FROM pg_stat_database
    WHERE datid = v_db;

    SELECT count(*)::numeric INTO v_logins_fallidos
    FROM audit.login_intentos
    WHERE exito = false AND fecha >= now() - interval '1 hour';

    SELECT count(*)::numeric INTO v_ips_bloqueadas
    FROM sec.ip_bloqueadas
    WHERE bloqueada_desde >= now() - interval '24 hours';

    PERFORM mon.fn_insertar_metrica('conexiones_activas', COALESCE(v_conexiones,0), 'conexiones');
    PERFORM mon.fn_insertar_metrica('deadlocks', COALESCE(v_deadlocks,0), 'eventos');
    PERFORM mon.fn_insertar_metrica('ratio_cache_hit', COALESCE(v_cache_hit,100), '%');
    PERFORM mon.fn_insertar_metrica('logins_fallidos_1h', COALESCE(v_logins_fallidos,0), 'intentos');
    PERFORM mon.fn_insertar_metrica('ips_bloqueadas_24h', COALESCE(v_ips_bloqueadas,0), 'ips');
END;
$$;


ALTER FUNCTION mon.fn_capturar_metricas_basicas() OWNER TO postgres;

--
-- Name: fn_evaluar_alertas_operacionales(); Type: FUNCTION; Schema: mon; Owner: postgres
--

CREATE FUNCTION mon.fn_evaluar_alertas_operacionales() RETURNS integer
    LANGUAGE plpgsql
    AS $$
DECLARE
    r record;
    v_disparar boolean;
    v_total int := 0;
BEGIN
    FOR r IN
        SELECT DISTINCT ON (u.id_umbral)
            u.id_umbral,
            u.nombre_metrica,
            u.operador,
            u.valor_umbral,
            u.severidad,
            u.descripcion,
            m.valor_numeric,
            m.fecha
        FROM mon.umbral_alertas u
        JOIN mon.metricas_sistema m ON m.nombre = u.nombre_metrica
        WHERE u.activo = true
        ORDER BY u.id_umbral, m.fecha DESC
    LOOP
        v_disparar := CASE r.operador
            WHEN '>' THEN r.valor_numeric > r.valor_umbral
            WHEN '>=' THEN r.valor_numeric >= r.valor_umbral
            WHEN '<' THEN r.valor_numeric < r.valor_umbral
            WHEN '<=' THEN r.valor_numeric <= r.valor_umbral
            WHEN '=' THEN r.valor_numeric = r.valor_umbral
            WHEN '<>' THEN r.valor_numeric <> r.valor_umbral
            ELSE false
        END;

        IF v_disparar THEN
            INSERT INTO mon.alertas_operacionales(tipo, severidad, mensaje, detalle)
            VALUES (
                r.nombre_metrica,
                r.severidad,
                r.descripcion,
                jsonb_build_object('valor', r.valor_numeric, 'umbral', r.valor_umbral, 'operador', r.operador, 'fecha_metrica', r.fecha)
            );
            v_total := v_total + 1;
        END IF;
    END LOOP;

    RETURN v_total;
END;
$$;


ALTER FUNCTION mon.fn_evaluar_alertas_operacionales() OWNER TO postgres;

--
-- Name: fn_insertar_metrica(text, numeric, text, text, jsonb); Type: FUNCTION; Schema: mon; Owner: postgres
--

CREATE FUNCTION mon.fn_insertar_metrica(p_nombre text, p_valor numeric, p_unidad text DEFAULT NULL::text, p_severidad text DEFAULT 'INFO'::text, p_detalle jsonb DEFAULT '{}'::jsonb) RETURNS void
    LANGUAGE plpgsql
    AS $$
BEGIN
    INSERT INTO mon.metricas_sistema(nombre, valor_numeric, unidad, severidad, detalle)
    VALUES (p_nombre, p_valor, p_unidad, p_severidad, COALESCE(p_detalle, '{}'::jsonb));
END;
$$;


ALTER FUNCTION mon.fn_insertar_metrica(p_nombre text, p_valor numeric, p_unidad text, p_severidad text, p_detalle jsonb) OWNER TO postgres;

--
-- Name: comando_backup_pg_dump(text); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.comando_backup_pg_dump(p_database text DEFAULT 'supermarket_db'::text) RETURNS text
    LANGUAGE sql STABLE
    AS $_$
    SELECT 'pg_dump -U postgres -d ' || quote_ident(p_database) ||
           ' -Fc | openssl enc -aes-256-cbc -salt -out /backups/' || p_database || '_$(date +%F_%H%M).backup.enc';
$_$;


ALTER FUNCTION ops.comando_backup_pg_dump(p_database text) OWNER TO postgres;

--
-- Name: comando_backup_pgbackrest(text); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.comando_backup_pgbackrest(p_stanza text DEFAULT 'supermarket'::text) RETURNS text
    LANGUAGE sql STABLE
    AS $$
    SELECT 'pgbackrest --stanza=' || quote_ident(p_stanza) || ' --type=full backup';
$$;


ALTER FUNCTION ops.comando_backup_pgbackrest(p_stanza text) OWNER TO postgres;

--
-- Name: plan_backup_empresarial(); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.plan_backup_empresarial() RETURNS TABLE(componente text, frecuencia text, herramienta text, comando_referencial text, objetivo text)
    LANGUAGE sql STABLE
    AS $$
    SELECT 'Backup completo'::text, 'Diario 02:00'::text, 'pgBackRest'::text,
           ops.comando_backup_pgbackrest('supermarket')::text,
           'Recuperación total de la base.'::text
    UNION ALL
    SELECT 'Backup lógico adicional', 'Diario 03:00', 'pg_dump',
           ops.comando_backup_pg_dump('supermarket_db'),
           'Copia portable para restauración lógica.'
    UNION ALL
    SELECT 'WAL archiving', 'Continuo', 'PostgreSQL archive_mode',
           'archive_mode=on; archive_command=''''pgbackrest --stanza=supermarket archive-push %p''''',
           'Recuperación a punto exacto en el tiempo.'
    UNION ALL
    SELECT 'Prueba restauración', 'Mensual', 'Servidor de respaldo',
           'Restaurar último backup en ambiente RESPALDO y ejecutar validaciones.',
           'Demostrar que el backup no está corrupto.';
$$;


ALTER FUNCTION ops.plan_backup_empresarial() OWNER TO postgres;

--
-- Name: plantilla_firewall_ufw(text, text); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.plantilla_firewall_ufw(p_backend_ip text DEFAULT '10.0.0.10'::text, p_admin_ip text DEFAULT '10.0.0.20'::text) RETURNS text
    LANGUAGE plpgsql STABLE
    AS $_$
BEGIN
    RETURN format($fmt$
# Comandos UFW de ejemplo para servidor Linux
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow from %s to any port 5432 proto tcp comment 'Backend autorizado PostgreSQL'
sudo ufw allow from %s to any port 5432 proto tcp comment 'Admin por VPN/IP autorizada'
sudo ufw enable
sudo ufw status verbose
$fmt$, p_backend_ip, p_admin_ip);
END;
$_$;


ALTER FUNCTION ops.plantilla_firewall_ufw(p_backend_ip text, p_admin_ip text) OWNER TO postgres;

--
-- Name: plantilla_pg_hba_conf_seguro(text, text); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.plantilla_pg_hba_conf_seguro(p_backend_cidr text DEFAULT '10.0.0.10/32'::text, p_admin_cidr text DEFAULT '10.0.0.20/32'::text) RETURNS text
    LANGUAGE plpgsql STABLE
    AS $_$
BEGIN
    RETURN format($fmt$
# pg_hba.conf recomendado para producción
# Reglas de ejemplo. Ajustar las IP reales de backend, VPN y administración.
# Primero bloquear accesos no autorizados y permitir solo SSL.

# Backend autorizado con SSL
hostssl supermarket_db sm_backend %s scram-sha-256

# Administrador por VPN/IP autorizada con SSL
hostssl supermarket_db sm_security_admin %s scram-sha-256

# Backups desde servidor de backup interno con SSL
hostssl supermarket_db sm_backup 10.0.0.30/32 scram-sha-256

# Rechazar cualquier otra conexión remota
hostnossl all all 0.0.0.0/0 reject
host all all 0.0.0.0/0 reject
$fmt$, p_backend_cidr, p_admin_cidr);
END;
$_$;


ALTER FUNCTION ops.plantilla_pg_hba_conf_seguro(p_backend_cidr text, p_admin_cidr text) OWNER TO postgres;

--
-- Name: plantilla_postgresql_conf_tls(); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.plantilla_postgresql_conf_tls() RETURNS text
    LANGUAGE sql STABLE
    AS $_$
SELECT $txt$
# postgresql.conf recomendado para producción
ssl = on
ssl_cert_file = 'server.crt'
ssl_key_file = 'server.key'
password_encryption = 'scram-sha-256'
log_connections = on
log_disconnections = on
log_line_prefix = '%m [%p] user=%u,db=%d,app=%a,client=%h '
log_min_duration_statement = 500
shared_preload_libraries = 'pg_stat_statements'
$txt$;
$_$;


ALTER FUNCTION ops.plantilla_postgresql_conf_tls() OWNER TO postgres;

--
-- Name: plantilla_replicacion_postgresql(); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.plantilla_replicacion_postgresql() RETURNS text
    LANGUAGE sql STABLE
    AS $_$
SELECT $txt$
# Plantilla conceptual de alta disponibilidad PostgreSQL
# 1. Activar WAL adecuado en el primario:
wal_level = replica
max_wal_senders = 10
hot_standby = on
archive_mode = on

# 2. Crear usuario de replicación con privilegio REPLICATION.
# 3. Crear réplica con pg_basebackup o herramienta HA.
# 4. Monitorear lag de replicación.
# 5. Definir procedimiento de failover controlado.
$txt$;
$_$;


ALTER FUNCTION ops.plantilla_replicacion_postgresql() OWNER TO postgres;

--
-- Name: registrar_backup_fin(uuid, boolean, text, bigint, text); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.registrar_backup_fin(p_id_backup uuid, p_exitoso boolean, p_hash_sha256 text DEFAULT NULL::text, p_tamano_bytes bigint DEFAULT NULL::bigint, p_mensaje text DEFAULT NULL::text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'ops', 'public'
    AS $$
BEGIN
    UPDATE ops.backup_ejecuciones
    SET finalizado_en = now(),
        estado = CASE WHEN p_exitoso THEN 'EXITOSO' ELSE 'FALLIDO' END,
        hash_sha256 = p_hash_sha256,
        tamano_bytes = p_tamano_bytes,
        mensaje = p_mensaje
    WHERE id_backup = p_id_backup;

    RETURN FOUND;
END;
$$;


ALTER FUNCTION ops.registrar_backup_fin(p_id_backup uuid, p_exitoso boolean, p_hash_sha256 text, p_tamano_bytes bigint, p_mensaje text) OWNER TO postgres;

--
-- Name: registrar_backup_inicio(text, text, bigint); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.registrar_backup_inicio(p_tipo text, p_ubicacion text, p_id_politica bigint DEFAULT NULL::bigint) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'ops', 'sec', 'public'
    AS $$
DECLARE
    v_id uuid;
BEGIN
    INSERT INTO ops.backup_ejecuciones(id_politica, tipo, ubicacion, estado)
    VALUES (p_id_politica, p_tipo, p_ubicacion, 'EN_PROCESO')
    RETURNING id_backup INTO v_id;

    RETURN v_id;
END;
$$;


ALTER FUNCTION ops.registrar_backup_inicio(p_tipo text, p_ubicacion text, p_id_politica bigint) OWNER TO postgres;

--
-- Name: registrar_estado_replicacion(text, text, integer, text, text); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.registrar_estado_replicacion(p_nombre_nodo text, p_estado text, p_lag_segundos integer DEFAULT NULL::integer, p_wal_lsn text DEFAULT NULL::text, p_observacion text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_id int;
BEGIN
    SELECT id_nodo INTO v_id FROM ops.ha_nodos WHERE nombre = p_nombre_nodo;
    IF v_id IS NULL THEN
        RAISE EXCEPTION 'Nodo HA no registrado: %', p_nombre_nodo;
    END IF;

    INSERT INTO ops.estado_replicacion(id_nodo, estado, lag_segundos, wal_lsn, observacion)
    VALUES (v_id, p_estado, p_lag_segundos, p_wal_lsn, p_observacion);
END;
$$;


ALTER FUNCTION ops.registrar_estado_replicacion(p_nombre_nodo text, p_estado text, p_lag_segundos integer, p_wal_lsn text, p_observacion text) OWNER TO postgres;

--
-- Name: registrar_prueba_restauracion(uuid, boolean, text); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.registrar_prueba_restauracion(p_id_backup uuid, p_exitosa boolean, p_mensaje text DEFAULT NULL::text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'ops', 'public'
    AS $$
BEGIN
    INSERT INTO ops.backup_verificaciones(id_backup, restauracion_exitosa, mensaje)
    VALUES (p_id_backup, p_exitosa, p_mensaje);

    IF p_exitosa THEN
        UPDATE ops.backup_ejecuciones SET estado = 'VERIFICADO' WHERE id_backup = p_id_backup;
    END IF;

    RETURN true;
END;
$$;


ALTER FUNCTION ops.registrar_prueba_restauracion(p_id_backup uuid, p_exitosa boolean, p_mensaje text) OWNER TO postgres;

--
-- Name: registrar_prueba_restauracion_empresarial(uuid, boolean, integer, integer, text, text); Type: FUNCTION; Schema: ops; Owner: postgres
--

CREATE FUNCTION ops.registrar_prueba_restauracion_empresarial(p_id_backup uuid, p_exitoso boolean, p_rpo_minutos integer, p_rto_minutos integer, p_verificacion_hash text DEFAULT NULL::text, p_observacion text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_id uuid;
BEGIN
    INSERT INTO ops.pruebas_restauracion_empresarial(
        id_backup, fecha_fin, exitoso, rpo_minutos, rto_minutos, verificacion_hash, observacion
    ) VALUES (
        p_id_backup, now(), p_exitoso, p_rpo_minutos, p_rto_minutos, p_verificacion_hash, p_observacion
    ) RETURNING id_prueba INTO v_id;

    RETURN v_id;
END;
$$;


ALTER FUNCTION ops.registrar_prueba_restauracion_empresarial(p_id_backup uuid, p_exitoso boolean, p_rpo_minutos integer, p_rto_minutos integer, p_verificacion_hash text, p_observacion text) OWNER TO postgres;

--
-- Name: fn_anonimizar_cliente(uuid, text); Type: FUNCTION; Schema: privacy; Owner: postgres
--

CREATE FUNCTION privacy.fn_anonimizar_cliente(p_id_cliente uuid, p_motivo text DEFAULT 'Anonimización por política de privacidad'::text) RETURNS boolean
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_hash text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM app.clientes WHERE id_cliente = p_id_cliente) THEN
        RETURN false;
    END IF;

    v_hash := encode(digest(p_id_cliente::text || ':' || now()::text, 'sha256'), 'hex');

    UPDATE app.clientes
    SET nombres = 'Cliente',
        apellidos = 'Anonimizado-' || substring(p_id_cliente::text, 1, 8),
        ci_enc = NULL,
        email_enc = NULL,
        telefono_enc = NULL,
        activo = false,
        updated_at = now()
    WHERE id_cliente = p_id_cliente;

    INSERT INTO privacy.anonimizaciones(id_cliente, motivo, hash_cliente, observacion)
    VALUES (p_id_cliente, p_motivo, v_hash, 'Datos personales reemplazados por identificador anónimo.');

    RETURN true;
END;
$$;


ALTER FUNCTION privacy.fn_anonimizar_cliente(p_id_cliente uuid, p_motivo text) OWNER TO postgres;

--
-- Name: fn_evaluar_clientes_para_anonimizar(date); Type: FUNCTION; Schema: privacy; Owner: postgres
--

CREATE FUNCTION privacy.fn_evaluar_clientes_para_anonimizar(p_fecha_corte date DEFAULT (CURRENT_DATE - 1095)) RETURNS TABLE(id_cliente uuid, cliente text, ultima_compra timestamp with time zone, recomendacion text)
    LANGUAGE sql STABLE
    AS $$
    SELECT
        c.id_cliente,
        (c.nombres || ' ' || c.apellidos)::text AS cliente,
        max(v.fecha) AS ultima_compra,
        CASE
            WHEN max(v.fecha) IS NULL THEN 'SIN_COMPRAS_REGISTRADAS'
            WHEN max(v.fecha)::date < p_fecha_corte THEN 'ANONIMIZAR'
            ELSE 'CONSERVAR'
        END AS recomendacion
    FROM app.clientes c
    LEFT JOIN app.ventas v ON v.id_cliente = c.id_cliente
    WHERE c.activo = true
    GROUP BY c.id_cliente, c.nombres, c.apellidos
    HAVING max(v.fecha) IS NULL OR max(v.fecha)::date < p_fecha_corte;
$$;


ALTER FUNCTION privacy.fn_evaluar_clientes_para_anonimizar(p_fecha_corte date) OWNER TO postgres;

--
-- Name: registrar_resultado_prueba(text, text, text, text); Type: FUNCTION; Schema: qa; Owner: postgres
--

CREATE FUNCTION qa.registrar_resultado_prueba(p_codigo text, p_resultado text, p_evidencia text DEFAULT NULL::text, p_observacion text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_id int;
    v_exec uuid;
BEGIN
    SELECT id_prueba INTO v_id FROM qa.pruebas_seguridad WHERE codigo = p_codigo AND activo = true;
    IF v_id IS NULL THEN
        RAISE EXCEPTION 'No existe prueba activa con código %', p_codigo;
    END IF;

    INSERT INTO qa.ejecuciones_pruebas(id_prueba, resultado, evidencia, observacion)
    VALUES (v_id, p_resultado, p_evidencia, p_observacion)
    RETURNING id_ejecucion INTO v_exec;

    RETURN v_exec;
END;
$$;


ALTER FUNCTION qa.registrar_resultado_prueba(p_codigo text, p_resultado text, p_evidencia text, p_observacion text) OWNER TO postgres;

--
-- Name: registrar_reporte(text, text, jsonb, boolean); Type: FUNCTION; Schema: rpt; Owner: postgres
--

CREATE FUNCTION rpt.registrar_reporte(p_tipo text, p_formato text DEFAULT 'PDF'::text, p_parametros jsonb DEFAULT '{}'::jsonb, p_confidencial boolean DEFAULT true) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'rpt', 'sec', 'app', 'public'
    AS $$
DECLARE
    v_id uuid;
    v_hash text;
BEGIN
    v_hash := encode(digest(COALESCE(p_tipo,'') || '|' || COALESCE(p_formato,'') || '|' || COALESCE(p_parametros::text,'') || '|' || now()::text, 'sha256'), 'hex');

    INSERT INTO rpt.reportes_generados(tipo, formato, parametros, generado_por, confidencial, hash_reporte)
    VALUES (p_tipo, p_formato, p_parametros, sec.current_user_id(), p_confidencial, v_hash)
    RETURNING id_reporte INTO v_id;

    RETURN v_id;
END;
$$;


ALTER FUNCTION rpt.registrar_reporte(p_tipo text, p_formato text, p_parametros jsonb, p_confidencial boolean) OWNER TO postgres;

--
-- Name: bloquear_ip(inet, text, integer, text, boolean); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.bloquear_ip(p_ip inet, p_motivo text, p_minutos integer DEFAULT NULL::integer, p_severidad text DEFAULT 'ALTA'::text, p_creada_por_ia boolean DEFAULT true) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'sec', 'ai', 'audit', 'app', 'public'
    AS $$
DECLARE
    v_minutos int;
BEGIN
    IF p_ip IS NULL THEN
        RETURN;
    END IF;

    v_minutos := COALESCE(p_minutos, sec.get_config_int('minutos_bloqueo_ip', 30));

    INSERT INTO sec.ip_bloqueadas(ip, motivo, bloqueada_hasta, severidad, creada_por_ia, activa)
    VALUES (
        p_ip,
        COALESCE(p_motivo, 'Bloqueo preventivo'),
        CASE WHEN v_minutos <= 0 THEN NULL ELSE now() + make_interval(mins => v_minutos) END,
        CASE WHEN p_severidad IN ('BAJA','MEDIA','ALTA','CRITICA') THEN p_severidad ELSE 'ALTA' END,
        p_creada_por_ia,
        true
    );
END;
$$;


ALTER FUNCTION sec.bloquear_ip(p_ip inet, p_motivo text, p_minutos integer, p_severidad text, p_creada_por_ia boolean) OWNER TO postgres;

--
-- Name: clear_app_context(); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.clear_app_context() RETURNS void
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM set_config('app.user_id', '', false);
    PERFORM set_config('app.username', '', false);
    PERFORM set_config('app.rol', '', false);
    PERFORM set_config('app.sucursal_id', '', false);
END;
$$;


ALTER FUNCTION sec.clear_app_context() OWNER TO postgres;

--
-- Name: conexion_ssl_activa(); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.conexion_ssl_activa() RETURNS boolean
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_ssl boolean;
BEGIN
    BEGIN
        SELECT s.ssl INTO v_ssl
        FROM pg_stat_ssl s
        WHERE s.pid = pg_backend_pid();
    EXCEPTION WHEN OTHERS THEN
        v_ssl := NULL;
    END;

    RETURN COALESCE(v_ssl, false);
END;
$$;


ALTER FUNCTION sec.conexion_ssl_activa() OWNER TO postgres;

--
-- Name: configurar_mfa_demo(text, text, boolean); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.configurar_mfa_demo(p_username text, p_codigo_demo text, p_activo boolean DEFAULT true) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'app', 'sec', 'public'
    AS $$
DECLARE
    v_user uuid;
BEGIN
    SELECT id_usuario INTO v_user FROM app.usuarios WHERE username = p_username;
    IF v_user IS NULL THEN
        RETURN false;
    END IF;

    INSERT INTO sec.usuario_mfa(id_usuario, activo, codigo_hash, codigo_expira_en)
    VALUES (v_user, p_activo, sec.hash_password(p_codigo_demo), now() + interval '365 days')
    ON CONFLICT (id_usuario) DO UPDATE
    SET activo = EXCLUDED.activo,
        codigo_hash = EXCLUDED.codigo_hash,
        codigo_expira_en = EXCLUDED.codigo_expira_en;

    RETURN true;
END;
$$;


ALTER FUNCTION sec.configurar_mfa_demo(p_username text, p_codigo_demo text, p_activo boolean) OWNER TO postgres;

--
-- Name: current_rol(); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.current_rol() RETURNS text
    LANGUAGE sql STABLE
    AS $$
    SELECT upper(COALESCE(NULLIF(current_setting('app.rol', true), ''), 'ANONIMO'));
$$;


ALTER FUNCTION sec.current_rol() OWNER TO postgres;

--
-- Name: current_sucursal_id(); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.current_sucursal_id() RETURNS integer
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v text;
BEGIN
    v := current_setting('app.sucursal_id', true);
    IF v IS NULL OR v = '' THEN
        RETURN NULL;
    END IF;
    RETURN v::int;
EXCEPTION
    WHEN OTHERS THEN
        RETURN NULL;
END;
$$;


ALTER FUNCTION sec.current_sucursal_id() OWNER TO postgres;

--
-- Name: current_user_id(); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.current_user_id() RETURNS uuid
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v text;
BEGIN
    v := current_setting('app.user_id', true);
    IF v IS NULL OR v = '' THEN
        RETURN NULL;
    END IF;
    RETURN v::uuid;
EXCEPTION
    WHEN OTHERS THEN
        RETURN NULL;
END;
$$;


ALTER FUNCTION sec.current_user_id() OWNER TO postgres;

--
-- Name: current_username(); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.current_username() RETURNS text
    LANGUAGE sql STABLE
    AS $$
    SELECT NULLIF(current_setting('app.username', true), '');
$$;


ALTER FUNCTION sec.current_username() OWNER TO postgres;

--
-- Name: decrypt_text(bytea); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.decrypt_text(p_data bytea) RETURNS text
    LANGUAGE plpgsql STABLE
    AS $$
BEGIN
    IF p_data IS NULL THEN
        RETURN NULL;
    END IF;

    RETURN pgp_sym_decrypt(p_data, sec.require_crypto_key());
EXCEPTION
    WHEN OTHERS THEN
        RETURN '[NO DESCIFRABLE]';
END;
$$;


ALTER FUNCTION sec.decrypt_text(p_data bytea) OWNER TO postgres;

--
-- Name: encrypt_text(text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.encrypt_text(p_text text) RETURNS bytea
    LANGUAGE plpgsql STABLE
    AS $$
BEGIN
    IF p_text IS NULL THEN
        RETURN NULL;
    END IF;

    RETURN pgp_sym_encrypt(
        p_text,
        sec.require_crypto_key(),
        'compress-algo=1, cipher-algo=aes256'
    );
END;
$$;


ALTER FUNCTION sec.encrypt_text(p_text text) OWNER TO postgres;

--
-- Name: finalizar_contexto_peticion(); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.finalizar_contexto_peticion() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'sec', 'public'
    AS $$
DECLARE
    v_sesion text;
BEGIN
    v_sesion := current_setting('app.session_id', true);
    IF v_sesion IS NOT NULL AND v_sesion <> '' THEN
        UPDATE sec.sesiones_activas
        SET estado = 'FINALIZADA', finalizada_en = now(), ultimo_uso_en = now()
        WHERE id_sesion = v_sesion::uuid;
    END IF;

    PERFORM sec.clear_app_context();
    PERFORM set_config('app.session_id', '', false);
END;
$$;


ALTER FUNCTION sec.finalizar_contexto_peticion() OWNER TO postgres;

--
-- Name: fn_calcular_proxima_rotacion_secreto(); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.fn_calcular_proxima_rotacion_secreto() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.ultima_rotacion IS NOT NULL THEN
        NEW.proxima_rotacion := NEW.ultima_rotacion + (NEW.rotacion_dias * interval '1 day');
    ELSE
        NEW.proxima_rotacion := NULL;
    END IF;

    RETURN NEW;
END;
$$;


ALTER FUNCTION sec.fn_calcular_proxima_rotacion_secreto() OWNER TO postgres;

--
-- Name: get_config_bool(text, boolean); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.get_config_bool(p_clave text, p_default boolean DEFAULT false) RETURNS boolean
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v text;
BEGIN
    SELECT valor INTO v FROM sec.configuracion_seguridad WHERE clave = p_clave;
    IF v IS NULL THEN
        RETURN p_default;
    END IF;
    RETURN lower(v) IN ('true', '1', 'yes', 'si', 'sí');
END;
$$;


ALTER FUNCTION sec.get_config_bool(p_clave text, p_default boolean) OWNER TO postgres;

--
-- Name: get_config_int(text, integer); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.get_config_int(p_clave text, p_default integer DEFAULT 0) RETURNS integer
    LANGUAGE plpgsql STABLE
    AS $_$
DECLARE
    v text;
BEGIN
    SELECT valor INTO v FROM sec.configuracion_seguridad WHERE clave = p_clave;
    IF v IS NULL OR v !~ '^[0-9]+$' THEN
        RETURN p_default;
    END IF;
    RETURN v::int;
END;
$_$;


ALTER FUNCTION sec.get_config_int(p_clave text, p_default integer) OWNER TO postgres;

--
-- Name: get_config_text(text, text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.get_config_text(p_clave text, p_default text DEFAULT NULL::text) RETURNS text
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v text;
BEGIN
    SELECT valor INTO v FROM sec.configuracion_seguridad WHERE clave = p_clave;
    RETURN COALESCE(v, p_default);
END;
$$;


ALTER FUNCTION sec.get_config_text(p_clave text, p_default text) OWNER TO postgres;

--
-- Name: hash_password(text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.hash_password(p_password text) RETURNS text
    LANGUAGE sql
    AS $$
    SELECT crypt(p_password, gen_salt('bf', 12));
$$;


ALTER FUNCTION sec.hash_password(p_password text) OWNER TO postgres;

--
-- Name: iniciar_contexto_peticion(uuid, text, text, integer, inet, text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.iniciar_contexto_peticion(p_id_usuario uuid, p_username text, p_rol text, p_id_sucursal integer, p_ip inet DEFAULT inet_client_addr(), p_user_agent text DEFAULT current_setting('application_name'::text, true)) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'sec', 'app', 'public'
    AS $$
DECLARE
    v_sesion uuid;
BEGIN
    PERFORM set_config('app.user_id', COALESCE(p_id_usuario::text,''), false);
    PERFORM set_config('app.username', COALESCE(p_username,''), false);
    PERFORM set_config('app.rol', COALESCE(p_rol,''), false);
    PERFORM set_config('app.sucursal_id', COALESCE(p_id_sucursal::text,''), false);

    INSERT INTO sec.sesiones_activas(id_usuario, username, rol, id_sucursal, ip, user_agent)
    VALUES (p_id_usuario, p_username, p_rol, p_id_sucursal, p_ip, p_user_agent)
    RETURNING id_sesion INTO v_sesion;

    PERFORM set_config('app.session_id', v_sesion::text, false);

    RETURN v_sesion;
END;
$$;


ALTER FUNCTION sec.iniciar_contexto_peticion(p_id_usuario uuid, p_username text, p_rol text, p_id_sucursal integer, p_ip inet, p_user_agent text) OWNER TO postgres;

--
-- Name: ip_esta_bloqueada(inet); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.ip_esta_bloqueada(p_ip inet) RETURNS boolean
    LANGUAGE plpgsql STABLE
    AS $$
BEGIN
    IF p_ip IS NULL THEN
        RETURN false;
    END IF;

    RETURN EXISTS (
        SELECT 1
        FROM sec.ip_bloqueadas b
        WHERE b.activa = true
          AND b.ip = p_ip
          AND (b.bloqueada_hasta IS NULL OR b.bloqueada_hasta > now())
    );
END;
$$;


ALTER FUNCTION sec.ip_esta_bloqueada(p_ip inet) OWNER TO postgres;

--
-- Name: ip_esta_permitida(inet, text, integer); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.ip_esta_permitida(p_ip inet, p_rol text DEFAULT NULL::text, p_id_sucursal integer DEFAULT NULL::integer) RETURNS boolean
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_firewall boolean;
    v_existen_reglas boolean;
BEGIN
    v_firewall := sec.get_config_bool('firewall_logico_activo', true);

    IF v_firewall = false THEN
        RETURN true;
    END IF;

    IF p_ip IS NULL THEN
        RETURN true;
    END IF;

    IF sec.ip_esta_bloqueada(p_ip) THEN
        RETURN false;
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM sec.ip_permitidas r
        WHERE r.activa = true
          AND (r.rol IS NULL OR r.rol = p_rol)
          AND (r.id_sucursal IS NULL OR r.id_sucursal = p_id_sucursal)
    ) INTO v_existen_reglas;

    IF v_existen_reglas = false THEN
        RETURN true;
    END IF;

    RETURN EXISTS (
        SELECT 1
        FROM sec.ip_permitidas r
        WHERE r.activa = true
          AND p_ip <<= r.red
          AND (r.rol IS NULL OR r.rol = p_rol)
          AND (r.id_sucursal IS NULL OR r.id_sucursal = p_id_sucursal)
    );
END;
$$;


ALTER FUNCTION sec.ip_esta_permitida(p_ip inet, p_rol text, p_id_sucursal integer) OWNER TO postgres;

--
-- Name: is_management_role(); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.is_management_role() RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
    SELECT sec.current_rol() IN ('ADMIN', 'GERENTE_GENERAL', 'AUDITOR', 'SISTEMA_IA');
$$;


ALTER FUNCTION sec.is_management_role() OWNER TO postgres;

--
-- Name: mask_ci(text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.mask_ci(p_ci text) RETURNS text
    LANGUAGE plpgsql IMMUTABLE
    AS $$
BEGIN
    IF p_ci IS NULL THEN
        RETURN NULL;
    END IF;

    IF length(p_ci) <= 3 THEN
        RETURN '***';
    END IF;

    RETURN repeat('*', greatest(length(p_ci) - 3, 0)) || right(p_ci, 3);
END;
$$;


ALTER FUNCTION sec.mask_ci(p_ci text) OWNER TO postgres;

--
-- Name: mask_email(text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.mask_email(p_email text) RETURNS text
    LANGUAGE plpgsql IMMUTABLE
    AS $$
DECLARE
    v_pos int;
BEGIN
    IF p_email IS NULL THEN
        RETURN NULL;
    END IF;

    v_pos := position('@' in p_email);

    IF v_pos <= 2 THEN
        RETURN '***@***';
    END IF;

    RETURN left(p_email, 1) || '***' || substring(p_email from v_pos);
END;
$$;


ALTER FUNCTION sec.mask_email(p_email text) OWNER TO postgres;

--
-- Name: mask_phone(text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.mask_phone(p_phone text) RETURNS text
    LANGUAGE plpgsql IMMUTABLE
    AS $$
BEGIN
    IF p_phone IS NULL THEN
        RETURN NULL;
    END IF;

    IF length(p_phone) <= 4 THEN
        RETURN '****';
    END IF;

    RETURN repeat('*', greatest(length(p_phone) - 4, 0)) || right(p_phone, 4);
END;
$$;


ALTER FUNCTION sec.mask_phone(p_phone text) OWNER TO postgres;

--
-- Name: password_es_fuerte(text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.password_es_fuerte(p_password text) RETURNS boolean
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    p sec.politica_password%ROWTYPE;
BEGIN
    SELECT * INTO p FROM sec.politica_password WHERE id_politica = 1;

    IF p_password IS NULL OR length(p_password) < p.min_longitud THEN
        RETURN false;
    END IF;
    IF p.exigir_mayuscula AND p_password !~ '[A-ZÁÉÍÓÚÑ]' THEN
        RETURN false;
    END IF;
    IF p.exigir_minuscula AND p_password !~ '[a-záéíóúñ]' THEN
        RETURN false;
    END IF;
    IF p.exigir_numero AND p_password !~ '[0-9]' THEN
        RETURN false;
    END IF;
    IF p.exigir_simbolo AND p_password !~ '[^A-Za-zÁÉÍÓÚÑáéíóúñ0-9]' THEN
        RETURN false;
    END IF;

    RETURN true;
END;
$$;


ALTER FUNCTION sec.password_es_fuerte(p_password text) OWNER TO postgres;

--
-- Name: registrar_referencia_secreto(text, text, text, text, integer); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.registrar_referencia_secreto(p_nombre text, p_proveedor text, p_ruta_referencia text, p_descripcion text DEFAULT NULL::text, p_rotacion_dias integer DEFAULT 90) RETURNS uuid
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_id uuid;
BEGIN
    INSERT INTO sec.secretos_referenciados(nombre, proveedor, ruta_referencia, descripcion, rotacion_dias, ultima_rotacion)
    VALUES (p_nombre, p_proveedor, p_ruta_referencia, p_descripcion, p_rotacion_dias, now())
    ON CONFLICT (nombre) DO UPDATE SET
        proveedor = EXCLUDED.proveedor,
        ruta_referencia = EXCLUDED.ruta_referencia,
        descripcion = EXCLUDED.descripcion,
        rotacion_dias = EXCLUDED.rotacion_dias,
        activo = true
    RETURNING id_secreto INTO v_id;

    RETURN v_id;
END;
$$;


ALTER FUNCTION sec.registrar_referencia_secreto(p_nombre text, p_proveedor text, p_ruta_referencia text, p_descripcion text, p_rotacion_dias integer) OWNER TO postgres;

--
-- Name: registrar_rotacion_secreto(text, text, text, text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.registrar_rotacion_secreto(p_nombre text, p_motivo text, p_resultado text DEFAULT 'EXITOSO'::text, p_observacion text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_id uuid;
BEGIN
    SELECT id_secreto INTO v_id
    FROM sec.secretos_referenciados
    WHERE nombre = p_nombre AND activo = true;

    IF v_id IS NULL THEN
        RAISE EXCEPTION 'No existe secreto activo con nombre %', p_nombre;
    END IF;

    INSERT INTO sec.rotaciones_secretos(id_secreto, motivo, resultado, observacion)
    VALUES (v_id, p_motivo, p_resultado, p_observacion);

    IF p_resultado = 'EXITOSO' THEN
        UPDATE sec.secretos_referenciados
        SET ultima_rotacion = now()
        WHERE id_secreto = v_id;
    END IF;
END;
$$;


ALTER FUNCTION sec.registrar_rotacion_secreto(p_nombre text, p_motivo text, p_resultado text, p_observacion text) OWNER TO postgres;

--
-- Name: require_crypto_key(); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.require_crypto_key() RETURNS text
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_key text;
BEGIN
    v_key := current_setting('app.crypto_key', true);

    IF v_key IS NULL OR length(v_key) < 16 THEN
        RAISE EXCEPTION 'Clave criptográfica no configurada. Ejecuta: SET app.crypto_key = ''tu_clave_larga_y_segura'';';
    END IF;

    RETURN v_key;
END;
$$;


ALTER FUNCTION sec.require_crypto_key() OWNER TO postgres;

--
-- Name: rol_en_horario_permitido(text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.rol_en_horario_permitido(p_rol text) RETURNS boolean
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_tz text;
    v_dow int;
    v_time time;
BEGIN
    v_tz := sec.get_config_text('timezone_negocio', 'America/La_Paz');
    v_dow := EXTRACT(DOW FROM (now() AT TIME ZONE v_tz));
    v_time := (now() AT TIME ZONE v_tz)::time;

    RETURN EXISTS (
        SELECT 1
        FROM sec.horarios_acceso h
        WHERE h.rol = p_rol
          AND h.dia_semana = v_dow
          AND h.permitido = true
          AND (
                (h.hora_inicio <= h.hora_fin AND v_time BETWEEN h.hora_inicio AND h.hora_fin)
                OR
                (h.hora_inicio > h.hora_fin AND (v_time >= h.hora_inicio OR v_time <= h.hora_fin))
          )
    );
END;
$$;


ALTER FUNCTION sec.rol_en_horario_permitido(p_rol text) OWNER TO postgres;

--
-- Name: validar_conexion_empresarial(inet, text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.validar_conexion_empresarial(p_ip inet DEFAULT inet_client_addr(), p_rol text DEFAULT current_setting('app.rol'::text, true)) RETURNS TABLE(control text, permitido boolean, detalle text)
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    v_tls_obligatorio boolean := sec.get_config_bool('tls_obligatorio', false);
BEGIN
    RETURN QUERY SELECT 'IP_BLOQUEADA'::text,
        NOT sec.ip_esta_bloqueada(p_ip),
        CASE WHEN sec.ip_esta_bloqueada(p_ip) THEN 'La IP está bloqueada por seguridad.' ELSE 'La IP no está bloqueada.' END;

    RETURN QUERY SELECT 'IP_PERMITIDA'::text,
        sec.ip_esta_permitida(p_ip, p_rol, sec.current_sucursal_id()),
        CASE WHEN sec.ip_esta_permitida(p_ip, p_rol, sec.current_sucursal_id()) THEN 'La IP cumple la política lógica.' ELSE 'La IP no está dentro de rangos permitidos.' END;

    RETURN QUERY SELECT 'HORARIO_PERMITIDO'::text,
        sec.rol_en_horario_permitido(COALESCE(p_rol, 'SIN_ROL')),
        CASE WHEN sec.rol_en_horario_permitido(COALESCE(p_rol, 'SIN_ROL')) THEN 'El rol está dentro del horario permitido.' ELSE 'Acceso fuera de horario.' END;

    RETURN QUERY SELECT 'TLS_ACTIVO'::text,
        CASE WHEN v_tls_obligatorio THEN sec.conexion_ssl_activa() ELSE true END,
        CASE
            WHEN v_tls_obligatorio AND sec.conexion_ssl_activa() THEN 'TLS activo.'
            WHEN v_tls_obligatorio AND NOT sec.conexion_ssl_activa() THEN 'TLS obligatorio, pero la conexión no aparece cifrada.'
            ELSE 'TLS no obligatorio en este ambiente de demostración.'
        END;
END;
$$;


ALTER FUNCTION sec.validar_conexion_empresarial(p_ip inet, p_rol text) OWNER TO postgres;

--
-- Name: verificar_mfa(uuid, text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.verificar_mfa(p_id_usuario uuid, p_codigo text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'sec', 'public'
    AS $$
DECLARE
    v_mfa sec.usuario_mfa%ROWTYPE;
BEGIN
    SELECT * INTO v_mfa
    FROM sec.usuario_mfa
    WHERE id_usuario = p_id_usuario AND activo = true;

    IF NOT FOUND THEN
        RETURN true;
    END IF;

    IF p_codigo IS NULL THEN
        RETURN false;
    END IF;

    IF v_mfa.codigo_expira_en IS NOT NULL AND v_mfa.codigo_expira_en < now() THEN
        RETURN false;
    END IF;

    IF sec.verify_password(p_codigo, v_mfa.codigo_hash) THEN
        UPDATE sec.usuario_mfa SET ultimo_uso_en = now() WHERE id_mfa = v_mfa.id_mfa;
        RETURN true;
    END IF;

    RETURN false;
END;
$$;


ALTER FUNCTION sec.verificar_mfa(p_id_usuario uuid, p_codigo text) OWNER TO postgres;

--
-- Name: verify_password(text, text); Type: FUNCTION; Schema: sec; Owner: postgres
--

CREATE FUNCTION sec.verify_password(p_password text, p_hash text) RETURNS boolean
    LANGUAGE sql
    AS $$
    SELECT crypt(p_password, p_hash) = p_hash;
$$;


ALTER FUNCTION sec.verify_password(p_password text, p_hash text) OWNER TO postgres;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: alertas_negocio; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.alertas_negocio (
    id_alerta bigint NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    tipo character varying(80) NOT NULL,
    descripcion text NOT NULL,
    id_sucursal integer,
    id_producto integer,
    prioridad character varying(20) DEFAULT 'MEDIA'::character varying NOT NULL,
    atendida boolean DEFAULT false NOT NULL,
    CONSTRAINT alertas_negocio_prioridad_check CHECK (((prioridad)::text = ANY ((ARRAY['BAJA'::character varying, 'MEDIA'::character varying, 'ALTA'::character varying])::text[])))
);


ALTER TABLE ai.alertas_negocio OWNER TO postgres;

--
-- Name: alertas_negocio_id_alerta_seq; Type: SEQUENCE; Schema: ai; Owner: postgres
--

CREATE SEQUENCE ai.alertas_negocio_id_alerta_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ai.alertas_negocio_id_alerta_seq OWNER TO postgres;

--
-- Name: alertas_negocio_id_alerta_seq; Type: SEQUENCE OWNED BY; Schema: ai; Owner: postgres
--

ALTER SEQUENCE ai.alertas_negocio_id_alerta_seq OWNED BY ai.alertas_negocio.id_alerta;


--
-- Name: alertas_seguridad; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.alertas_seguridad (
    id_alerta bigint NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    severidad character varying(20) NOT NULL,
    tipo character varying(80) NOT NULL,
    descripcion text NOT NULL,
    id_sucursal integer,
    id_usuario uuid,
    id_venta uuid,
    atendida boolean DEFAULT false NOT NULL,
    atendida_por uuid,
    atendida_en timestamp with time zone,
    CONSTRAINT alertas_seguridad_severidad_check CHECK (((severidad)::text = ANY ((ARRAY['BAJA'::character varying, 'MEDIA'::character varying, 'ALTA'::character varying, 'CRITICA'::character varying])::text[])))
);


ALTER TABLE ai.alertas_seguridad OWNER TO postgres;

--
-- Name: alertas_seguridad_id_alerta_seq; Type: SEQUENCE; Schema: ai; Owner: postgres
--

CREATE SEQUENCE ai.alertas_seguridad_id_alerta_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ai.alertas_seguridad_id_alerta_seq OWNER TO postgres;

--
-- Name: alertas_seguridad_id_alerta_seq; Type: SEQUENCE OWNED BY; Schema: ai; Owner: postgres
--

ALTER SEQUENCE ai.alertas_seguridad_id_alerta_seq OWNED BY ai.alertas_seguridad.id_alerta;


--
-- Name: entrenamientos_modelo; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.entrenamientos_modelo (
    id_entrenamiento uuid DEFAULT gen_random_uuid() NOT NULL,
    id_modelo uuid NOT NULL,
    fecha_inicio timestamp with time zone DEFAULT now() NOT NULL,
    fecha_fin timestamp with time zone,
    dataset_desde date,
    dataset_hasta date,
    metricas jsonb DEFAULT '{}'::jsonb NOT NULL,
    estado character varying(30) DEFAULT 'PENDIENTE'::character varying NOT NULL,
    observacion text,
    CONSTRAINT entrenamientos_modelo_estado_check CHECK (((estado)::text = ANY ((ARRAY['PENDIENTE'::character varying, 'EN_PROCESO'::character varying, 'EXITOSO'::character varying, 'FALLIDO'::character varying])::text[])))
);


ALTER TABLE ai.entrenamientos_modelo OWNER TO postgres;

--
-- Name: features_venta; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.features_venta (
    id_venta uuid NOT NULL,
    id_sucursal integer NOT NULL,
    id_cajero uuid NOT NULL,
    fecha timestamp with time zone NOT NULL,
    hora integer NOT NULL,
    dia_semana integer NOT NULL,
    total numeric(12,2) NOT NULL,
    descuento_pct numeric(8,4) DEFAULT 0 NOT NULL,
    cantidad_items integer DEFAULT 0 NOT NULL,
    promedio_sucursal numeric(12,2),
    desviacion_sucursal numeric(12,2),
    zscore_total numeric(12,4),
    fuera_horario boolean DEFAULT false NOT NULL,
    features_json jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE ai.features_venta OWNER TO postgres;

--
-- Name: feedback_predicciones; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.feedback_predicciones (
    id_feedback uuid DEFAULT gen_random_uuid() NOT NULL,
    id_prediccion uuid NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    revisado_por text DEFAULT CURRENT_USER,
    etiqueta_real character varying(30) NOT NULL,
    comentario text,
    CONSTRAINT feedback_predicciones_etiqueta_real_check CHECK (((etiqueta_real)::text = ANY ((ARRAY['FALSO_POSITIVO'::character varying, 'VERDADERO_POSITIVO'::character varying, 'FALSO_NEGATIVO'::character varying, 'NORMAL'::character varying, 'DESCONOCIDO'::character varying])::text[])))
);


ALTER TABLE ai.feedback_predicciones OWNER TO postgres;

--
-- Name: modelos_ia; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.modelos_ia (
    id_modelo uuid DEFAULT gen_random_uuid() NOT NULL,
    nombre character varying(120) NOT NULL,
    tipo character varying(50) NOT NULL,
    version character varying(30) DEFAULT '1.0'::character varying NOT NULL,
    proveedor character varying(60) DEFAULT 'SQL_RULES'::character varying NOT NULL,
    endpoint_referencia text,
    descripcion text NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    umbral_bajo numeric(5,2) DEFAULT 30 NOT NULL,
    umbral_medio numeric(5,2) DEFAULT 60 NOT NULL,
    umbral_alto numeric(5,2) DEFAULT 80 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT modelos_ia_proveedor_check CHECK (((proveedor)::text = ANY ((ARRAY['SQL_RULES'::character varying, 'PYTHON_SKLEARN'::character varying, 'PYTHON_XGBOOST'::character varying, 'PROPHET'::character varying, 'LLM'::character varying, 'SERVICIO_EXTERNO'::character varying, 'OTRO'::character varying])::text[]))),
    CONSTRAINT modelos_ia_tipo_check CHECK (((tipo)::text = ANY ((ARRAY['FRAUDE_VENTAS'::character varying, 'ACCESO_ANOMALO'::character varying, 'DEMANDA'::character varying, 'REPOSICION'::character varying, 'CHATBOT_GERENCIAL'::character varying, 'SEGMENTACION_CLIENTES'::character varying, 'OTRO'::character varying])::text[])))
);


ALTER TABLE ai.modelos_ia OWNER TO postgres;

--
-- Name: prediccion_demanda; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.prediccion_demanda (
    id_prediccion bigint NOT NULL,
    fecha_generacion timestamp with time zone DEFAULT now() NOT NULL,
    id_sucursal integer NOT NULL,
    id_producto integer NOT NULL,
    dias_analizados integer NOT NULL,
    cantidad_estimada numeric(12,2) NOT NULL,
    metodo character varying(80) DEFAULT 'PROMEDIO_MOVIL_SQL'::character varying NOT NULL,
    observacion text
);


ALTER TABLE ai.prediccion_demanda OWNER TO postgres;

--
-- Name: prediccion_demanda_id_prediccion_seq; Type: SEQUENCE; Schema: ai; Owner: postgres
--

CREATE SEQUENCE ai.prediccion_demanda_id_prediccion_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ai.prediccion_demanda_id_prediccion_seq OWNER TO postgres;

--
-- Name: prediccion_demanda_id_prediccion_seq; Type: SEQUENCE OWNED BY; Schema: ai; Owner: postgres
--

ALTER SEQUENCE ai.prediccion_demanda_id_prediccion_seq OWNED BY ai.prediccion_demanda.id_prediccion;


--
-- Name: predicciones_externas; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.predicciones_externas (
    id_prediccion bigint NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    modelo character varying(120) NOT NULL,
    modulo character varying(120) NOT NULL,
    entrada jsonb NOT NULL,
    salida jsonb NOT NULL,
    confianza numeric(5,2),
    CONSTRAINT predicciones_externas_confianza_check CHECK (((confianza >= (0)::numeric) AND (confianza <= (100)::numeric)))
);


ALTER TABLE ai.predicciones_externas OWNER TO postgres;

--
-- Name: predicciones_externas_id_prediccion_seq; Type: SEQUENCE; Schema: ai; Owner: postgres
--

CREATE SEQUENCE ai.predicciones_externas_id_prediccion_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ai.predicciones_externas_id_prediccion_seq OWNER TO postgres;

--
-- Name: predicciones_externas_id_prediccion_seq; Type: SEQUENCE OWNED BY; Schema: ai; Owner: postgres
--

ALTER SEQUENCE ai.predicciones_externas_id_prediccion_seq OWNED BY ai.predicciones_externas.id_prediccion;


--
-- Name: predicciones_modelo; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.predicciones_modelo (
    id_prediccion uuid DEFAULT gen_random_uuid() NOT NULL,
    id_modelo uuid,
    entidad_tipo character varying(60) NOT NULL,
    entidad_id text NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    score numeric(6,2) NOT NULL,
    nivel character varying(20) NOT NULL,
    explicacion jsonb DEFAULT '{}'::jsonb NOT NULL,
    accion_recomendada text,
    estado character varying(30) DEFAULT 'PENDIENTE'::character varying NOT NULL,
    CONSTRAINT predicciones_modelo_estado_check CHECK (((estado)::text = ANY ((ARRAY['PENDIENTE'::character varying, 'REVISADO'::character varying, 'DESCARTADO'::character varying, 'CONFIRMADO'::character varying])::text[]))),
    CONSTRAINT predicciones_modelo_nivel_check CHECK (((nivel)::text = ANY ((ARRAY['BAJO'::character varying, 'MEDIO'::character varying, 'ALTO'::character varying, 'CRITICO'::character varying])::text[]))),
    CONSTRAINT predicciones_modelo_score_check CHECK (((score >= (0)::numeric) AND (score <= (100)::numeric)))
);


ALTER TABLE ai.predicciones_modelo OWNER TO postgres;

--
-- Name: resultados_modelo_externo; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.resultados_modelo_externo (
    id_resultado uuid DEFAULT gen_random_uuid() NOT NULL,
    id_solicitud uuid NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    respuesta jsonb NOT NULL,
    score numeric(6,2),
    nivel character varying(20),
    explicacion jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT resultados_modelo_externo_nivel_check CHECK (((nivel)::text = ANY ((ARRAY['BAJO'::character varying, 'MEDIO'::character varying, 'ALTO'::character varying, 'CRITICO'::character varying])::text[])))
);


ALTER TABLE ai.resultados_modelo_externo OWNER TO postgres;

--
-- Name: riesgos_acceso; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.riesgos_acceso (
    id_riesgo bigint NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    username character varying(60),
    id_usuario uuid,
    rol character varying(50),
    id_sucursal integer,
    ip inet,
    user_agent text,
    riesgo numeric(5,2) NOT NULL,
    severidad character varying(20) NOT NULL,
    factores jsonb DEFAULT '{}'::jsonb NOT NULL,
    accion_tomada text,
    CONSTRAINT riesgos_acceso_riesgo_check CHECK (((riesgo >= (0)::numeric) AND (riesgo <= (100)::numeric))),
    CONSTRAINT riesgos_acceso_severidad_check CHECK (((severidad)::text = ANY ((ARRAY['BAJA'::character varying, 'MEDIA'::character varying, 'ALTA'::character varying, 'CRITICA'::character varying])::text[])))
);


ALTER TABLE ai.riesgos_acceso OWNER TO postgres;

--
-- Name: riesgos_acceso_id_riesgo_seq; Type: SEQUENCE; Schema: ai; Owner: postgres
--

CREATE SEQUENCE ai.riesgos_acceso_id_riesgo_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ai.riesgos_acceso_id_riesgo_seq OWNER TO postgres;

--
-- Name: riesgos_acceso_id_riesgo_seq; Type: SEQUENCE OWNED BY; Schema: ai; Owner: postgres
--

ALTER SEQUENCE ai.riesgos_acceso_id_riesgo_seq OWNED BY ai.riesgos_acceso.id_riesgo;


--
-- Name: riesgos_venta; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.riesgos_venta (
    id_riesgo bigint NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    id_venta uuid NOT NULL,
    id_sucursal integer,
    id_cajero uuid,
    riesgo numeric(5,2) NOT NULL,
    severidad character varying(20) NOT NULL,
    factores jsonb DEFAULT '{}'::jsonb NOT NULL,
    recomendacion text,
    CONSTRAINT riesgos_venta_riesgo_check CHECK (((riesgo >= (0)::numeric) AND (riesgo <= (100)::numeric))),
    CONSTRAINT riesgos_venta_severidad_check CHECK (((severidad)::text = ANY ((ARRAY['BAJA'::character varying, 'MEDIA'::character varying, 'ALTA'::character varying, 'CRITICA'::character varying])::text[])))
);


ALTER TABLE ai.riesgos_venta OWNER TO postgres;

--
-- Name: riesgos_venta_id_riesgo_seq; Type: SEQUENCE; Schema: ai; Owner: postgres
--

CREATE SEQUENCE ai.riesgos_venta_id_riesgo_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ai.riesgos_venta_id_riesgo_seq OWNER TO postgres;

--
-- Name: riesgos_venta_id_riesgo_seq; Type: SEQUENCE OWNED BY; Schema: ai; Owner: postgres
--

ALTER SEQUENCE ai.riesgos_venta_id_riesgo_seq OWNED BY ai.riesgos_venta.id_riesgo;


--
-- Name: solicitudes_modelo_externo; Type: TABLE; Schema: ai; Owner: postgres
--

CREATE TABLE ai.solicitudes_modelo_externo (
    id_solicitud uuid DEFAULT gen_random_uuid() NOT NULL,
    id_modelo uuid,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    entidad_tipo character varying(60) NOT NULL,
    entidad_id text NOT NULL,
    payload jsonb NOT NULL,
    estado character varying(30) DEFAULT 'PENDIENTE'::character varying NOT NULL,
    observacion text,
    CONSTRAINT solicitudes_modelo_externo_estado_check CHECK (((estado)::text = ANY ((ARRAY['PENDIENTE'::character varying, 'ENVIADO'::character varying, 'RESPONDIDO'::character varying, 'FALLIDO'::character varying])::text[])))
);


ALTER TABLE ai.solicitudes_modelo_externo OWNER TO postgres;

--
-- Name: v_alertas_pendientes; Type: VIEW; Schema: ai; Owner: postgres
--

CREATE VIEW ai.v_alertas_pendientes WITH (security_invoker='true') AS
 SELECT 'SEGURIDAD'::text AS origen,
    alertas_seguridad.id_alerta,
    alertas_seguridad.fecha,
    alertas_seguridad.severidad AS prioridad,
    alertas_seguridad.tipo,
    alertas_seguridad.descripcion,
    alertas_seguridad.id_sucursal,
    alertas_seguridad.id_usuario,
    alertas_seguridad.id_venta,
    alertas_seguridad.atendida
   FROM ai.alertas_seguridad
  WHERE (alertas_seguridad.atendida = false)
UNION ALL
 SELECT 'NEGOCIO'::text AS origen,
    alertas_negocio.id_alerta,
    alertas_negocio.fecha,
    alertas_negocio.prioridad,
    alertas_negocio.tipo,
    alertas_negocio.descripcion,
    alertas_negocio.id_sucursal,
    NULL::uuid AS id_usuario,
    NULL::uuid AS id_venta,
    alertas_negocio.atendida
   FROM ai.alertas_negocio
  WHERE (alertas_negocio.atendida = false);


ALTER VIEW ai.v_alertas_pendientes OWNER TO postgres;

--
-- Name: v_panel_ia_avanzada; Type: VIEW; Schema: ai; Owner: postgres
--

CREATE VIEW ai.v_panel_ia_avanzada AS
 SELECT m.nombre AS modelo,
    m.tipo,
    m.version,
    m.proveedor,
    count(p.id_prediccion) AS total_predicciones,
    count(p.id_prediccion) FILTER (WHERE ((p.nivel)::text = ANY ((ARRAY['ALTO'::character varying, 'CRITICO'::character varying])::text[]))) AS predicciones_altas,
    max(p.fecha) AS ultima_prediccion
   FROM (ai.modelos_ia m
     LEFT JOIN ai.predicciones_modelo p ON ((p.id_modelo = m.id_modelo)))
  GROUP BY m.id_modelo, m.nombre, m.tipo, m.version, m.proveedor
  ORDER BY m.tipo, m.nombre;


ALTER VIEW ai.v_panel_ia_avanzada OWNER TO postgres;

--
-- Name: cajas; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.cajas (
    id_caja integer NOT NULL,
    id_sucursal integer NOT NULL,
    codigo character varying(30) NOT NULL,
    descripcion character varying(120),
    activo boolean DEFAULT true NOT NULL
);


ALTER TABLE app.cajas OWNER TO postgres;

--
-- Name: cajas_id_caja_seq; Type: SEQUENCE; Schema: app; Owner: postgres
--

CREATE SEQUENCE app.cajas_id_caja_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE app.cajas_id_caja_seq OWNER TO postgres;

--
-- Name: cajas_id_caja_seq; Type: SEQUENCE OWNED BY; Schema: app; Owner: postgres
--

ALTER SEQUENCE app.cajas_id_caja_seq OWNED BY app.cajas.id_caja;


--
-- Name: categorias; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.categorias (
    id_categoria integer NOT NULL,
    nombre character varying(100) NOT NULL,
    descripcion text,
    activo boolean DEFAULT true NOT NULL
);


ALTER TABLE app.categorias OWNER TO postgres;

--
-- Name: categorias_id_categoria_seq; Type: SEQUENCE; Schema: app; Owner: postgres
--

CREATE SEQUENCE app.categorias_id_categoria_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE app.categorias_id_categoria_seq OWNER TO postgres;

--
-- Name: categorias_id_categoria_seq; Type: SEQUENCE OWNED BY; Schema: app; Owner: postgres
--

ALTER SEQUENCE app.categorias_id_categoria_seq OWNED BY app.categorias.id_categoria;


--
-- Name: clientes; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.clientes (
    id_cliente uuid DEFAULT gen_random_uuid() NOT NULL,
    nombres character varying(100) NOT NULL,
    apellidos character varying(100) NOT NULL,
    ci_enc bytea,
    email_enc bytea,
    telefono_enc bytea,
    id_sucursal_registro integer NOT NULL,
    creado_por uuid,
    activo boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY app.clientes FORCE ROW LEVEL SECURITY;


ALTER TABLE app.clientes OWNER TO postgres;

--
-- Name: devoluciones; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.devoluciones (
    id_devolucion uuid DEFAULT gen_random_uuid() NOT NULL,
    id_venta uuid NOT NULL,
    id_producto integer NOT NULL,
    cantidad numeric(12,2) NOT NULL,
    motivo text NOT NULL,
    autorizado_por uuid,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT devoluciones_cantidad_check CHECK ((cantidad > (0)::numeric))
);


ALTER TABLE app.devoluciones OWNER TO postgres;

--
-- Name: inventario; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.inventario (
    id_sucursal integer NOT NULL,
    id_producto integer NOT NULL,
    stock_actual numeric(12,2) DEFAULT 0 NOT NULL,
    stock_minimo numeric(12,2) DEFAULT 10 NOT NULL,
    stock_maximo numeric(12,2) DEFAULT 100 NOT NULL,
    ubicacion character varying(100),
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT inventario_check CHECK ((stock_maximo >= stock_minimo)),
    CONSTRAINT inventario_stock_actual_check CHECK ((stock_actual >= (0)::numeric)),
    CONSTRAINT inventario_stock_minimo_check CHECK ((stock_minimo >= (0)::numeric))
);

ALTER TABLE ONLY app.inventario FORCE ROW LEVEL SECURITY;


ALTER TABLE app.inventario OWNER TO postgres;

--
-- Name: movimientos_inventario; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.movimientos_inventario (
    id_movimiento bigint NOT NULL,
    id_sucursal integer NOT NULL,
    id_producto integer NOT NULL,
    tipo character varying(30) NOT NULL,
    cantidad numeric(12,2) NOT NULL,
    stock_anterior numeric(12,2) NOT NULL,
    stock_nuevo numeric(12,2) NOT NULL,
    referencia character varying(120),
    descripcion text,
    realizado_por uuid,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT movimientos_inventario_cantidad_check CHECK ((cantidad > (0)::numeric)),
    CONSTRAINT movimientos_inventario_tipo_check CHECK (((tipo)::text = ANY ((ARRAY['ENTRADA'::character varying, 'SALIDA'::character varying, 'AJUSTE'::character varying, 'VENTA'::character varying, 'DEVOLUCION'::character varying])::text[])))
);

ALTER TABLE ONLY app.movimientos_inventario FORCE ROW LEVEL SECURITY;


ALTER TABLE app.movimientos_inventario OWNER TO postgres;

--
-- Name: movimientos_inventario_id_movimiento_seq; Type: SEQUENCE; Schema: app; Owner: postgres
--

CREATE SEQUENCE app.movimientos_inventario_id_movimiento_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE app.movimientos_inventario_id_movimiento_seq OWNER TO postgres;

--
-- Name: movimientos_inventario_id_movimiento_seq; Type: SEQUENCE OWNED BY; Schema: app; Owner: postgres
--

ALTER SEQUENCE app.movimientos_inventario_id_movimiento_seq OWNED BY app.movimientos_inventario.id_movimiento;


--
-- Name: pedidos_virtuales; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.pedidos_virtuales (
    id_pedido uuid DEFAULT gen_random_uuid() NOT NULL,
    codigo character varying(40) NOT NULL,
    cliente text NOT NULL,
    telefono_ci text NOT NULL,
    sucursal text NOT NULL,
    estado character varying(20) DEFAULT 'PENDIENTE'::character varying NOT NULL,
    total_estimado numeric(12,2) DEFAULT 0 NOT NULL,
    items jsonb DEFAULT '[]'::jsonb NOT NULL,
    fecha_creacion timestamp with time zone DEFAULT now() NOT NULL,
    fecha_confirmacion timestamp with time zone,
    id_venta uuid,
    observacion text,
    CONSTRAINT chk_pedidos_virtuales_estado CHECK (((estado)::text = ANY ((ARRAY['PENDIENTE'::character varying, 'CONFIRMADO'::character varying, 'CANCELADO'::character varying, 'VENCIDO'::character varying])::text[])))
);


ALTER TABLE app.pedidos_virtuales OWNER TO postgres;

--
-- Name: productos; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.productos (
    id_producto integer NOT NULL,
    codigo_barra character varying(60) NOT NULL,
    nombre character varying(150) NOT NULL,
    descripcion text,
    id_categoria integer NOT NULL,
    id_proveedor integer,
    precio_compra numeric(12,2) NOT NULL,
    precio_venta numeric(12,2) NOT NULL,
    unidad_medida character varying(30) DEFAULT 'unidad'::character varying NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT productos_check CHECK ((precio_venta >= precio_compra)),
    CONSTRAINT productos_precio_compra_check CHECK ((precio_compra >= (0)::numeric))
);


ALTER TABLE app.productos OWNER TO postgres;

--
-- Name: productos_id_producto_seq; Type: SEQUENCE; Schema: app; Owner: postgres
--

CREATE SEQUENCE app.productos_id_producto_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE app.productos_id_producto_seq OWNER TO postgres;

--
-- Name: productos_id_producto_seq; Type: SEQUENCE OWNED BY; Schema: app; Owner: postgres
--

ALTER SEQUENCE app.productos_id_producto_seq OWNED BY app.productos.id_producto;


--
-- Name: proveedores; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.proveedores (
    id_proveedor integer NOT NULL,
    razon_social character varying(150) NOT NULL,
    nit character varying(40),
    contacto character varying(120),
    email_enc bytea,
    telefono_enc bytea,
    direccion character varying(200),
    activo boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE app.proveedores OWNER TO postgres;

--
-- Name: proveedores_id_proveedor_seq; Type: SEQUENCE; Schema: app; Owner: postgres
--

CREATE SEQUENCE app.proveedores_id_proveedor_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE app.proveedores_id_proveedor_seq OWNER TO postgres;

--
-- Name: proveedores_id_proveedor_seq; Type: SEQUENCE OWNED BY; Schema: app; Owner: postgres
--

ALTER SEQUENCE app.proveedores_id_proveedor_seq OWNED BY app.proveedores.id_proveedor;


--
-- Name: roles; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.roles (
    id_rol integer NOT NULL,
    nombre character varying(50) NOT NULL,
    descripcion text NOT NULL,
    nivel_seguridad integer DEFAULT 1 NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    CONSTRAINT roles_nivel_seguridad_check CHECK (((nivel_seguridad >= 1) AND (nivel_seguridad <= 10)))
);


ALTER TABLE app.roles OWNER TO postgres;

--
-- Name: roles_id_rol_seq; Type: SEQUENCE; Schema: app; Owner: postgres
--

CREATE SEQUENCE app.roles_id_rol_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE app.roles_id_rol_seq OWNER TO postgres;

--
-- Name: roles_id_rol_seq; Type: SEQUENCE OWNED BY; Schema: app; Owner: postgres
--

ALTER SEQUENCE app.roles_id_rol_seq OWNED BY app.roles.id_rol;


--
-- Name: sucursales; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.sucursales (
    id_sucursal integer NOT NULL,
    nombre character varying(80) NOT NULL,
    ciudad character varying(80) DEFAULT 'La Paz'::character varying NOT NULL,
    zona character varying(80) NOT NULL,
    direccion character varying(200) NOT NULL,
    telefono character varying(30),
    activo boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE app.sucursales OWNER TO postgres;

--
-- Name: sucursales_id_sucursal_seq; Type: SEQUENCE; Schema: app; Owner: postgres
--

CREATE SEQUENCE app.sucursales_id_sucursal_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE app.sucursales_id_sucursal_seq OWNER TO postgres;

--
-- Name: sucursales_id_sucursal_seq; Type: SEQUENCE OWNED BY; Schema: app; Owner: postgres
--

ALTER SEQUENCE app.sucursales_id_sucursal_seq OWNED BY app.sucursales.id_sucursal;


--
-- Name: usuarios; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.usuarios (
    id_usuario uuid DEFAULT gen_random_uuid() NOT NULL,
    username character varying(60) NOT NULL,
    password_hash text NOT NULL,
    nombre_completo character varying(150) NOT NULL,
    email_enc bytea,
    telefono_enc bytea,
    id_rol integer NOT NULL,
    id_sucursal integer,
    activo boolean DEFAULT true NOT NULL,
    intentos_fallidos integer DEFAULT 0 NOT NULL,
    bloqueado_hasta timestamp with time zone,
    last_login_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    password_cambiado_en timestamp with time zone DEFAULT now() NOT NULL,
    requiere_cambio_password boolean DEFAULT false NOT NULL,
    CONSTRAINT ck_usuario_sucursal CHECK (((id_sucursal IS NOT NULL) OR (id_rol = ANY (ARRAY[1, 2, 3, 6]))))
);


ALTER TABLE app.usuarios OWNER TO postgres;

--
-- Name: v_clientes_seguro; Type: VIEW; Schema: app; Owner: postgres
--

CREATE VIEW app.v_clientes_seguro WITH (security_invoker='true') AS
 SELECT c.id_cliente,
    c.nombres,
    c.apellidos,
        CASE
            WHEN (sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'AUDITOR'::text])) THEN sec.decrypt_text(c.ci_enc)
            ELSE sec.mask_ci(sec.decrypt_text(c.ci_enc))
        END AS ci,
        CASE
            WHEN (sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'AUDITOR'::text])) THEN sec.decrypt_text(c.email_enc)
            ELSE sec.mask_email(sec.decrypt_text(c.email_enc))
        END AS email,
        CASE
            WHEN (sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'AUDITOR'::text])) THEN sec.decrypt_text(c.telefono_enc)
            ELSE sec.mask_phone(sec.decrypt_text(c.telefono_enc))
        END AS telefono,
    s.nombre AS sucursal_registro,
    c.activo,
    c.created_at
   FROM (app.clientes c
     JOIN app.sucursales s ON ((s.id_sucursal = c.id_sucursal_registro)));


ALTER VIEW app.v_clientes_seguro OWNER TO postgres;

--
-- Name: v_inventario_general; Type: VIEW; Schema: app; Owner: postgres
--

CREATE VIEW app.v_inventario_general WITH (security_invoker='true') AS
 SELECT s.nombre AS sucursal,
    p.codigo_barra,
    p.nombre AS producto,
    c.nombre AS categoria,
    i.stock_actual,
    i.stock_minimo,
    i.stock_maximo,
        CASE
            WHEN (i.stock_actual <= i.stock_minimo) THEN 'STOCK_BAJO'::text
            WHEN (i.stock_actual >= i.stock_maximo) THEN 'SOBRESTOCK'::text
            ELSE 'NORMAL'::text
        END AS estado_stock,
    p.precio_venta,
    i.ubicacion,
    i.updated_at
   FROM (((app.inventario i
     JOIN app.sucursales s ON ((s.id_sucursal = i.id_sucursal)))
     JOIN app.productos p ON ((p.id_producto = i.id_producto)))
     JOIN app.categorias c ON ((c.id_categoria = p.id_categoria)));


ALTER VIEW app.v_inventario_general OWNER TO postgres;

--
-- Name: v_pedidos_virtuales; Type: VIEW; Schema: app; Owner: postgres
--

CREATE VIEW app.v_pedidos_virtuales AS
 SELECT id_pedido,
    codigo,
    cliente,
    telefono_ci,
    sucursal,
    estado,
    total_estimado,
    items,
    fecha_creacion,
    fecha_confirmacion,
    id_venta,
    observacion
   FROM app.pedidos_virtuales
  ORDER BY fecha_creacion DESC;


ALTER VIEW app.v_pedidos_virtuales OWNER TO postgres;

--
-- Name: v_usuarios_seguro; Type: VIEW; Schema: app; Owner: postgres
--

CREATE VIEW app.v_usuarios_seguro WITH (security_invoker='true') AS
 SELECT u.id_usuario,
    u.username,
    u.nombre_completo,
    r.nombre AS rol,
    s.nombre AS sucursal,
        CASE
            WHEN (sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'AUDITOR'::text])) THEN sec.decrypt_text(u.email_enc)
            ELSE sec.mask_email(sec.decrypt_text(u.email_enc))
        END AS email,
        CASE
            WHEN (sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'AUDITOR'::text])) THEN sec.decrypt_text(u.telefono_enc)
            ELSE sec.mask_phone(sec.decrypt_text(u.telefono_enc))
        END AS telefono,
    u.activo,
    u.last_login_at
   FROM ((app.usuarios u
     JOIN app.roles r ON ((r.id_rol = u.id_rol)))
     LEFT JOIN app.sucursales s ON ((s.id_sucursal = u.id_sucursal)));


ALTER VIEW app.v_usuarios_seguro OWNER TO postgres;

--
-- Name: ventas; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.ventas (
    id_venta uuid DEFAULT gen_random_uuid() NOT NULL,
    id_sucursal integer NOT NULL,
    id_caja integer NOT NULL,
    id_cliente uuid,
    id_cajero uuid NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    subtotal numeric(12,2) DEFAULT 0 NOT NULL,
    descuento numeric(12,2) DEFAULT 0 NOT NULL,
    impuesto numeric(12,2) DEFAULT 0 NOT NULL,
    total numeric(12,2) DEFAULT 0 NOT NULL,
    metodo_pago character varying(30) NOT NULL,
    estado character varying(30) DEFAULT 'COMPLETADA'::character varying NOT NULL,
    observacion text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ventas_descuento_check CHECK ((descuento >= (0)::numeric)),
    CONSTRAINT ventas_estado_check CHECK (((estado)::text = ANY ((ARRAY['PENDIENTE'::character varying, 'COMPLETADA'::character varying, 'ANULADA'::character varying])::text[]))),
    CONSTRAINT ventas_impuesto_check CHECK ((impuesto >= (0)::numeric)),
    CONSTRAINT ventas_metodo_pago_check CHECK (((metodo_pago)::text = ANY ((ARRAY['EFECTIVO'::character varying, 'TARJETA'::character varying, 'QR'::character varying, 'TRANSFERENCIA'::character varying, 'MIXTO'::character varying])::text[]))),
    CONSTRAINT ventas_subtotal_check CHECK ((subtotal >= (0)::numeric)),
    CONSTRAINT ventas_total_check CHECK ((total >= (0)::numeric))
);

ALTER TABLE ONLY app.ventas FORCE ROW LEVEL SECURITY;


ALTER TABLE app.ventas OWNER TO postgres;

--
-- Name: v_ventas_resumen; Type: VIEW; Schema: app; Owner: postgres
--

CREATE VIEW app.v_ventas_resumen WITH (security_invoker='true') AS
 SELECT v.id_venta,
    s.nombre AS sucursal,
    cj.codigo AS caja,
    u.username AS cajero,
    v.fecha,
    v.subtotal,
    v.descuento,
    v.impuesto,
    v.total,
    v.metodo_pago,
    v.estado
   FROM (((app.ventas v
     JOIN app.sucursales s ON ((s.id_sucursal = v.id_sucursal)))
     JOIN app.cajas cj ON ((cj.id_caja = v.id_caja)))
     JOIN app.usuarios u ON ((u.id_usuario = v.id_cajero)));


ALTER VIEW app.v_ventas_resumen OWNER TO postgres;

--
-- Name: venta_detalle; Type: TABLE; Schema: app; Owner: postgres
--

CREATE TABLE app.venta_detalle (
    id_detalle bigint NOT NULL,
    id_venta uuid NOT NULL,
    id_producto integer NOT NULL,
    cantidad numeric(12,2) NOT NULL,
    precio_unitario numeric(12,2) DEFAULT 0 NOT NULL,
    subtotal numeric(12,2) DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT venta_detalle_cantidad_check CHECK ((cantidad > (0)::numeric)),
    CONSTRAINT venta_detalle_precio_unitario_check CHECK ((precio_unitario >= (0)::numeric)),
    CONSTRAINT venta_detalle_subtotal_check CHECK ((subtotal >= (0)::numeric))
);

ALTER TABLE ONLY app.venta_detalle FORCE ROW LEVEL SECURITY;


ALTER TABLE app.venta_detalle OWNER TO postgres;

--
-- Name: venta_detalle_id_detalle_seq; Type: SEQUENCE; Schema: app; Owner: postgres
--

CREATE SEQUENCE app.venta_detalle_id_detalle_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE app.venta_detalle_id_detalle_seq OWNER TO postgres;

--
-- Name: venta_detalle_id_detalle_seq; Type: SEQUENCE OWNED BY; Schema: app; Owner: postgres
--

ALTER SEQUENCE app.venta_detalle_id_detalle_seq OWNED BY app.venta_detalle.id_detalle;


--
-- Name: eventos; Type: TABLE; Schema: audit; Owner: postgres
--

CREATE TABLE audit.eventos (
    id_evento bigint NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    usuario_db text DEFAULT CURRENT_USER NOT NULL,
    usuario_app text,
    rol_app text,
    sucursal_app integer,
    esquema text NOT NULL,
    tabla text NOT NULL,
    operacion text NOT NULL,
    fila_pk text,
    datos_antes jsonb,
    datos_despues jsonb,
    ip inet DEFAULT inet_client_addr(),
    observacion text,
    hash_anterior text,
    hash_evento text,
    criticidad character varying(20) DEFAULT 'NORMAL'::character varying NOT NULL,
    CONSTRAINT eventos_criticidad_check CHECK (((criticidad)::text = ANY ((ARRAY['NORMAL'::character varying, 'ALTA'::character varying, 'CRITICA'::character varying])::text[])))
);


ALTER TABLE audit.eventos OWNER TO postgres;

--
-- Name: eventos_id_evento_seq; Type: SEQUENCE; Schema: audit; Owner: postgres
--

CREATE SEQUENCE audit.eventos_id_evento_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE audit.eventos_id_evento_seq OWNER TO postgres;

--
-- Name: eventos_id_evento_seq; Type: SEQUENCE OWNED BY; Schema: audit; Owner: postgres
--

ALTER SEQUENCE audit.eventos_id_evento_seq OWNED BY audit.eventos.id_evento;


--
-- Name: login_intentos; Type: TABLE; Schema: audit; Owner: postgres
--

CREATE TABLE audit.login_intentos (
    id_login bigint NOT NULL,
    username character varying(60) NOT NULL,
    exito boolean NOT NULL,
    motivo text,
    ip inet DEFAULT inet_client_addr(),
    programa text DEFAULT current_setting('application_name'::text, true),
    fecha timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE audit.login_intentos OWNER TO postgres;

--
-- Name: login_intentos_id_login_seq; Type: SEQUENCE; Schema: audit; Owner: postgres
--

CREATE SEQUENCE audit.login_intentos_id_login_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE audit.login_intentos_id_login_seq OWNER TO postgres;

--
-- Name: login_intentos_id_login_seq; Type: SEQUENCE OWNED BY; Schema: audit; Owner: postgres
--

ALTER SEQUENCE audit.login_intentos_id_login_seq OWNED BY audit.login_intentos.id_login;


--
-- Name: v_eventos_recientes; Type: VIEW; Schema: audit; Owner: postgres
--

CREATE VIEW audit.v_eventos_recientes AS
 SELECT id_evento,
    fecha,
    usuario_db,
    usuario_app,
    rol_app,
    sucursal_app,
    esquema,
    tabla,
    operacion,
    fila_pk,
    ip
   FROM audit.eventos
  ORDER BY fecha DESC;


ALTER VIEW audit.v_eventos_recientes OWNER TO postgres;

--
-- Name: v_integridad_auditoria; Type: VIEW; Schema: audit; Owner: postgres
--

CREATE VIEW audit.v_integridad_auditoria AS
 SELECT id_evento,
    valido,
    hash_guardado,
    hash_recalculado
   FROM audit.verificar_integridad_cadena() verificar_integridad_cadena(id_evento, valido, hash_guardado, hash_recalculado);


ALTER VIEW audit.v_integridad_auditoria OWNER TO postgres;

--
-- Name: ambientes; Type: TABLE; Schema: gov; Owner: postgres
--

CREATE TABLE gov.ambientes (
    id_ambiente integer NOT NULL,
    nombre character varying(40) NOT NULL,
    descripcion text NOT NULL,
    permite_datos_reales boolean DEFAULT false NOT NULL,
    requiere_tls boolean DEFAULT true NOT NULL,
    requiere_backup boolean DEFAULT true NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ambientes_nombre_check CHECK (((nombre)::text = ANY ((ARRAY['DESARROLLO'::character varying, 'PRUEBAS'::character varying, 'PRODUCCION'::character varying, 'RESPALDO'::character varying, 'ANALITICA'::character varying])::text[])))
);


ALTER TABLE gov.ambientes OWNER TO postgres;

--
-- Name: ambientes_id_ambiente_seq; Type: SEQUENCE; Schema: gov; Owner: postgres
--

CREATE SEQUENCE gov.ambientes_id_ambiente_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE gov.ambientes_id_ambiente_seq OWNER TO postgres;

--
-- Name: ambientes_id_ambiente_seq; Type: SEQUENCE OWNED BY; Schema: gov; Owner: postgres
--

ALTER SEQUENCE gov.ambientes_id_ambiente_seq OWNED BY gov.ambientes.id_ambiente;


--
-- Name: controles_seguridad; Type: TABLE; Schema: gov; Owner: postgres
--

CREATE TABLE gov.controles_seguridad (
    id_control bigint NOT NULL,
    codigo character varying(40) NOT NULL,
    categoria character varying(80) NOT NULL,
    nombre character varying(160) NOT NULL,
    descripcion text NOT NULL,
    nivel_criticidad character varying(20) NOT NULL,
    responsable character varying(120) DEFAULT 'Administrador de Seguridad'::character varying NOT NULL,
    estado character varying(30) DEFAULT 'PROPUESTO'::character varying NOT NULL,
    evidencia text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT controles_seguridad_estado_check CHECK (((estado)::text = ANY ((ARRAY['PROPUESTO'::character varying, 'IMPLEMENTADO'::character varying, 'EN_REVISION'::character varying, 'NO_APLICA'::character varying])::text[]))),
    CONSTRAINT controles_seguridad_nivel_criticidad_check CHECK (((nivel_criticidad)::text = ANY ((ARRAY['BAJO'::character varying, 'MEDIO'::character varying, 'ALTO'::character varying, 'CRITICO'::character varying])::text[])))
);


ALTER TABLE gov.controles_seguridad OWNER TO postgres;

--
-- Name: controles_seguridad_id_control_seq; Type: SEQUENCE; Schema: gov; Owner: postgres
--

CREATE SEQUENCE gov.controles_seguridad_id_control_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE gov.controles_seguridad_id_control_seq OWNER TO postgres;

--
-- Name: controles_seguridad_id_control_seq; Type: SEQUENCE OWNED BY; Schema: gov; Owner: postgres
--

ALTER SEQUENCE gov.controles_seguridad_id_control_seq OWNED BY gov.controles_seguridad.id_control;


--
-- Name: versiones_base_datos; Type: TABLE; Schema: gov; Owner: postgres
--

CREATE TABLE gov.versiones_base_datos (
    id_version bigint NOT NULL,
    version character varying(30) NOT NULL,
    descripcion text NOT NULL,
    aplicado_por text DEFAULT CURRENT_USER,
    hash_script text,
    fecha_aplicacion timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE gov.versiones_base_datos OWNER TO postgres;

--
-- Name: versiones_base_datos_id_version_seq; Type: SEQUENCE; Schema: gov; Owner: postgres
--

CREATE SEQUENCE gov.versiones_base_datos_id_version_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE gov.versiones_base_datos_id_version_seq OWNER TO postgres;

--
-- Name: versiones_base_datos_id_version_seq; Type: SEQUENCE OWNED BY; Schema: gov; Owner: postgres
--

ALTER SEQUENCE gov.versiones_base_datos_id_version_seq OWNED BY gov.versiones_base_datos.id_version;


--
-- Name: fuentes_externas; Type: TABLE; Schema: integ; Owner: postgres
--

CREATE TABLE integ.fuentes_externas (
    id_fuente bigint NOT NULL,
    nombre character varying(100) NOT NULL,
    tipo character varying(40) NOT NULL,
    host_seguro text NOT NULL,
    base_datos text,
    puerto integer,
    usa_ssl boolean DEFAULT true NOT NULL,
    activa boolean DEFAULT true NOT NULL,
    descripcion text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT fuentes_externas_tipo_check CHECK (((tipo)::text = ANY ((ARRAY['POSTGRESQL'::character varying, 'MYSQL'::character varying, 'SQLSERVER'::character varying, 'ORACLE'::character varying, 'API'::character varying, 'OTRO'::character varying])::text[])))
);


ALTER TABLE integ.fuentes_externas OWNER TO postgres;

--
-- Name: fuentes_externas_id_fuente_seq; Type: SEQUENCE; Schema: integ; Owner: postgres
--

CREATE SEQUENCE integ.fuentes_externas_id_fuente_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE integ.fuentes_externas_id_fuente_seq OWNER TO postgres;

--
-- Name: fuentes_externas_id_fuente_seq; Type: SEQUENCE OWNED BY; Schema: integ; Owner: postgres
--

ALTER SEQUENCE integ.fuentes_externas_id_fuente_seq OWNED BY integ.fuentes_externas.id_fuente;


--
-- Name: sincronizaciones; Type: TABLE; Schema: integ; Owner: postgres
--

CREATE TABLE integ.sincronizaciones (
    id_sinc bigint NOT NULL,
    id_fuente bigint,
    modulo character varying(100) NOT NULL,
    iniciado_en timestamp with time zone DEFAULT now() NOT NULL,
    finalizado_en timestamp with time zone,
    estado character varying(20) DEFAULT 'EN_PROCESO'::character varying NOT NULL,
    filas_leidas integer DEFAULT 0,
    filas_insertadas integer DEFAULT 0,
    filas_actualizadas integer DEFAULT 0,
    mensaje text,
    CONSTRAINT sincronizaciones_estado_check CHECK (((estado)::text = ANY ((ARRAY['EN_PROCESO'::character varying, 'EXITOSO'::character varying, 'FALLIDO'::character varying])::text[])))
);


ALTER TABLE integ.sincronizaciones OWNER TO postgres;

--
-- Name: sincronizaciones_id_sinc_seq; Type: SEQUENCE; Schema: integ; Owner: postgres
--

CREATE SEQUENCE integ.sincronizaciones_id_sinc_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE integ.sincronizaciones_id_sinc_seq OWNER TO postgres;

--
-- Name: sincronizaciones_id_sinc_seq; Type: SEQUENCE OWNED BY; Schema: integ; Owner: postgres
--

ALTER SEQUENCE integ.sincronizaciones_id_sinc_seq OWNED BY integ.sincronizaciones.id_sinc;


--
-- Name: alertas_operacionales; Type: TABLE; Schema: mon; Owner: postgres
--

CREATE TABLE mon.alertas_operacionales (
    id_alerta uuid DEFAULT gen_random_uuid() NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    tipo character varying(80) NOT NULL,
    severidad character varying(20) NOT NULL,
    mensaje text NOT NULL,
    detalle jsonb DEFAULT '{}'::jsonb NOT NULL,
    estado character varying(30) DEFAULT 'ABIERTA'::character varying NOT NULL,
    atendido_por text,
    atendido_at timestamp with time zone,
    CONSTRAINT alertas_operacionales_estado_check CHECK (((estado)::text = ANY ((ARRAY['ABIERTA'::character varying, 'EN_REVISION'::character varying, 'CERRADA'::character varying])::text[]))),
    CONSTRAINT alertas_operacionales_severidad_check CHECK (((severidad)::text = ANY ((ARRAY['BAJA'::character varying, 'MEDIA'::character varying, 'ALTA'::character varying, 'CRITICA'::character varying])::text[])))
);


ALTER TABLE mon.alertas_operacionales OWNER TO postgres;

--
-- Name: metricas_sistema; Type: TABLE; Schema: mon; Owner: postgres
--

CREATE TABLE mon.metricas_sistema (
    id_metrica bigint NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    nombre character varying(100) NOT NULL,
    valor_numeric numeric(18,4),
    valor_texto text,
    unidad character varying(30),
    severidad character varying(20) DEFAULT 'INFO'::character varying NOT NULL,
    detalle jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT metricas_sistema_severidad_check CHECK (((severidad)::text = ANY ((ARRAY['INFO'::character varying, 'BAJA'::character varying, 'MEDIA'::character varying, 'ALTA'::character varying, 'CRITICA'::character varying])::text[])))
);


ALTER TABLE mon.metricas_sistema OWNER TO postgres;

--
-- Name: metricas_sistema_id_metrica_seq; Type: SEQUENCE; Schema: mon; Owner: postgres
--

CREATE SEQUENCE mon.metricas_sistema_id_metrica_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE mon.metricas_sistema_id_metrica_seq OWNER TO postgres;

--
-- Name: metricas_sistema_id_metrica_seq; Type: SEQUENCE OWNED BY; Schema: mon; Owner: postgres
--

ALTER SEQUENCE mon.metricas_sistema_id_metrica_seq OWNED BY mon.metricas_sistema.id_metrica;


--
-- Name: umbral_alertas; Type: TABLE; Schema: mon; Owner: postgres
--

CREATE TABLE mon.umbral_alertas (
    id_umbral integer NOT NULL,
    nombre_metrica character varying(100) NOT NULL,
    operador character varying(10) NOT NULL,
    valor_umbral numeric(18,4) NOT NULL,
    severidad character varying(20) NOT NULL,
    descripcion text NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    CONSTRAINT umbral_alertas_operador_check CHECK (((operador)::text = ANY ((ARRAY['>'::character varying, '>='::character varying, '<'::character varying, '<='::character varying, '='::character varying, '<>'::character varying])::text[]))),
    CONSTRAINT umbral_alertas_severidad_check CHECK (((severidad)::text = ANY ((ARRAY['BAJA'::character varying, 'MEDIA'::character varying, 'ALTA'::character varying, 'CRITICA'::character varying])::text[])))
);


ALTER TABLE mon.umbral_alertas OWNER TO postgres;

--
-- Name: umbral_alertas_id_umbral_seq; Type: SEQUENCE; Schema: mon; Owner: postgres
--

CREATE SEQUENCE mon.umbral_alertas_id_umbral_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE mon.umbral_alertas_id_umbral_seq OWNER TO postgres;

--
-- Name: umbral_alertas_id_umbral_seq; Type: SEQUENCE OWNED BY; Schema: mon; Owner: postgres
--

ALTER SEQUENCE mon.umbral_alertas_id_umbral_seq OWNED BY mon.umbral_alertas.id_umbral;


--
-- Name: backup_ejecuciones; Type: TABLE; Schema: ops; Owner: postgres
--

CREATE TABLE ops.backup_ejecuciones (
    id_backup uuid DEFAULT gen_random_uuid() NOT NULL,
    id_politica bigint,
    tipo character varying(30) NOT NULL,
    iniciado_en timestamp with time zone DEFAULT now() NOT NULL,
    finalizado_en timestamp with time zone,
    ubicacion text NOT NULL,
    cifrado boolean DEFAULT true NOT NULL,
    comprimido boolean DEFAULT true NOT NULL,
    hash_sha256 text,
    tamano_bytes bigint,
    estado character varying(20) DEFAULT 'EN_PROCESO'::character varying NOT NULL,
    mensaje text,
    ejecutado_por text DEFAULT COALESCE(sec.current_username(), (CURRENT_USER)::text) NOT NULL,
    CONSTRAINT backup_ejecuciones_estado_check CHECK (((estado)::text = ANY ((ARRAY['EN_PROCESO'::character varying, 'EXITOSO'::character varying, 'FALLIDO'::character varying, 'VERIFICADO'::character varying])::text[]))),
    CONSTRAINT backup_ejecuciones_tipo_check CHECK (((tipo)::text = ANY ((ARRAY['COMPLETO'::character varying, 'INCREMENTAL'::character varying, 'WAL'::character varying, 'OFFSITE'::character varying, 'PRUEBA_RESTAURACION'::character varying])::text[])))
);


ALTER TABLE ops.backup_ejecuciones OWNER TO postgres;

--
-- Name: politicas_retencion_backup; Type: TABLE; Schema: ops; Owner: postgres
--

CREATE TABLE ops.politicas_retencion_backup (
    id_politica integer NOT NULL,
    nombre character varying(80) NOT NULL,
    tipo_backup character varying(30) NOT NULL,
    conservar_dias integer NOT NULL,
    minimo_copias integer DEFAULT 1 NOT NULL,
    descripcion text,
    activo boolean DEFAULT true NOT NULL,
    CONSTRAINT politicas_retencion_backup_conservar_dias_check CHECK ((conservar_dias > 0)),
    CONSTRAINT politicas_retencion_backup_minimo_copias_check CHECK ((minimo_copias > 0)),
    CONSTRAINT politicas_retencion_backup_tipo_backup_check CHECK (((tipo_backup)::text = ANY ((ARRAY['COMPLETO'::character varying, 'INCREMENTAL'::character varying, 'WAL'::character varying, 'PRUEBA_RESTAURACION'::character varying])::text[])))
);


ALTER TABLE ops.politicas_retencion_backup OWNER TO postgres;

--
-- Name: v_cumplimiento_backup_empresarial; Type: VIEW; Schema: ops; Owner: postgres
--

CREATE VIEW ops.v_cumplimiento_backup_empresarial AS
 SELECT p.nombre AS politica,
    p.tipo_backup,
    p.conservar_dias,
    p.minimo_copias,
    count(b.id_backup) FILTER (WHERE (b.iniciado_en >= (now() - make_interval(days => p.conservar_dias)))) AS copias_en_retencion,
        CASE
            WHEN (count(b.id_backup) FILTER (WHERE (b.iniciado_en >= (now() - make_interval(days => p.conservar_dias)))) >= p.minimo_copias) THEN 'CUMPLE'::text
            ELSE 'NO_CUMPLE'::text
        END AS estado
   FROM (ops.politicas_retencion_backup p
     LEFT JOIN ops.backup_ejecuciones b ON ((((b.tipo)::text = (p.tipo_backup)::text) AND ((b.estado)::text = ANY ((ARRAY['EXITOSO'::character varying, 'VERIFICADO'::character varying])::text[])))))
  GROUP BY p.id_politica, p.nombre, p.tipo_backup, p.conservar_dias, p.minimo_copias;


ALTER VIEW ops.v_cumplimiento_backup_empresarial OWNER TO postgres;

--
-- Name: ip_bloqueadas; Type: TABLE; Schema: sec; Owner: postgres
--

CREATE TABLE sec.ip_bloqueadas (
    id_bloqueo bigint NOT NULL,
    ip inet NOT NULL,
    motivo text NOT NULL,
    bloqueada_desde timestamp with time zone DEFAULT now() NOT NULL,
    bloqueada_hasta timestamp with time zone,
    severidad character varying(20) DEFAULT 'ALTA'::character varying NOT NULL,
    creada_por_ia boolean DEFAULT false NOT NULL,
    activa boolean DEFAULT true NOT NULL,
    CONSTRAINT ip_bloqueadas_severidad_check CHECK (((severidad)::text = ANY ((ARRAY['BAJA'::character varying, 'MEDIA'::character varying, 'ALTA'::character varying, 'CRITICA'::character varying])::text[])))
);


ALTER TABLE sec.ip_bloqueadas OWNER TO postgres;

--
-- Name: v_dashboard_seguridad_operativa; Type: VIEW; Schema: mon; Owner: postgres
--

CREATE VIEW mon.v_dashboard_seguridad_operativa AS
 SELECT 'ALERTAS_OPERACIONALES_ABIERTAS'::text AS indicador,
    (count(*))::numeric AS valor,
    'alertas'::text AS unidad,
    max(alertas_operacionales.fecha) AS actualizado
   FROM mon.alertas_operacionales
  WHERE ((alertas_operacionales.estado)::text <> 'CERRADA'::text)
UNION ALL
 SELECT 'ALERTAS_IA_PENDIENTES'::text AS indicador,
    (count(*))::numeric AS valor,
    'alertas'::text AS unidad,
    max(alertas_seguridad.fecha) AS actualizado
   FROM ai.alertas_seguridad
  WHERE (alertas_seguridad.atendida = false)
UNION ALL
 SELECT 'IPS_BLOQUEADAS_ACTIVAS'::text AS indicador,
    (count(*))::numeric AS valor,
    'ips'::text AS unidad,
    max(ip_bloqueadas.bloqueada_desde) AS actualizado
   FROM sec.ip_bloqueadas
  WHERE ((ip_bloqueadas.activa = true) AND ((ip_bloqueadas.bloqueada_hasta IS NULL) OR (ip_bloqueadas.bloqueada_hasta > now())))
UNION ALL
 SELECT 'BACKUPS_NO_CUMPLEN'::text AS indicador,
    (count(*))::numeric AS valor,
    'politicas'::text AS unidad,
    now() AS actualizado
   FROM ops.v_cumplimiento_backup_empresarial
  WHERE (v_cumplimiento_backup_empresarial.estado = 'NO_CUMPLE'::text);


ALTER VIEW mon.v_dashboard_seguridad_operativa OWNER TO postgres;

--
-- Name: backup_configuracion_automatica; Type: TABLE; Schema: ops; Owner: postgres
--

CREATE TABLE ops.backup_configuracion_automatica (
    id_configuracion smallint DEFAULT 1 NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    frecuencia_horas integer DEFAULT 24 NOT NULL,
    ultima_ejecucion timestamp with time zone,
    proxima_ejecucion timestamp with time zone,
    estado_ultima_ejecucion character varying(20) DEFAULT 'SIN_EJECUCION'::character varying CONSTRAINT backup_configuracion_automatic_estado_ultima_ejecucion_not_null NOT NULL,
    ultimo_id_backup uuid,
    ultimo_archivo text,
    ultimo_mensaje text,
    actualizado_por text DEFAULT CURRENT_USER NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT backup_configuracion_automatica_estado_ultima_ejecucion_check CHECK (((estado_ultima_ejecucion)::text = ANY ((ARRAY['SIN_EJECUCION'::character varying, 'PROGRAMADO'::character varying, 'EN_PROCESO'::character varying, 'EXITOSO'::character varying, 'FALLIDO'::character varying, 'DESACTIVADO'::character varying])::text[]))),
    CONSTRAINT backup_configuracion_automatica_frecuencia_horas_check CHECK ((frecuencia_horas = ANY (ARRAY[1, 4, 7, 9, 12, 24]))),
    CONSTRAINT backup_configuracion_automatica_id_configuracion_check CHECK ((id_configuracion = 1))
);


ALTER TABLE ops.backup_configuracion_automatica OWNER TO postgres;

--
-- Name: backup_politicas; Type: TABLE; Schema: ops; Owner: postgres
--

CREATE TABLE ops.backup_politicas (
    id_politica bigint NOT NULL,
    nombre character varying(80) NOT NULL,
    tipo character varying(30) NOT NULL,
    frecuencia character varying(80) NOT NULL,
    hora_recomendada time without time zone,
    retencion_dias integer DEFAULT 30 NOT NULL,
    cifrado_obligatorio boolean DEFAULT true NOT NULL,
    compresion_obligatoria boolean DEFAULT true NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    descripcion text,
    CONSTRAINT backup_politicas_tipo_check CHECK (((tipo)::text = ANY ((ARRAY['COMPLETO'::character varying, 'INCREMENTAL'::character varying, 'WAL'::character varying, 'OFFSITE'::character varying, 'PRUEBA_RESTAURACION'::character varying])::text[])))
);


ALTER TABLE ops.backup_politicas OWNER TO postgres;

--
-- Name: backup_politicas_id_politica_seq; Type: SEQUENCE; Schema: ops; Owner: postgres
--

CREATE SEQUENCE ops.backup_politicas_id_politica_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ops.backup_politicas_id_politica_seq OWNER TO postgres;

--
-- Name: backup_politicas_id_politica_seq; Type: SEQUENCE OWNED BY; Schema: ops; Owner: postgres
--

ALTER SEQUENCE ops.backup_politicas_id_politica_seq OWNED BY ops.backup_politicas.id_politica;


--
-- Name: backup_verificaciones; Type: TABLE; Schema: ops; Owner: postgres
--

CREATE TABLE ops.backup_verificaciones (
    id_verificacion bigint NOT NULL,
    id_backup uuid NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    verificado_por text DEFAULT COALESCE(sec.current_username(), (CURRENT_USER)::text) NOT NULL,
    restauracion_exitosa boolean NOT NULL,
    mensaje text
);


ALTER TABLE ops.backup_verificaciones OWNER TO postgres;

--
-- Name: backup_verificaciones_id_verificacion_seq; Type: SEQUENCE; Schema: ops; Owner: postgres
--

CREATE SEQUENCE ops.backup_verificaciones_id_verificacion_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ops.backup_verificaciones_id_verificacion_seq OWNER TO postgres;

--
-- Name: backup_verificaciones_id_verificacion_seq; Type: SEQUENCE OWNED BY; Schema: ops; Owner: postgres
--

ALTER SEQUENCE ops.backup_verificaciones_id_verificacion_seq OWNED BY ops.backup_verificaciones.id_verificacion;


--
-- Name: destinos_backup; Type: TABLE; Schema: ops; Owner: postgres
--

CREATE TABLE ops.destinos_backup (
    id_destino integer NOT NULL,
    nombre character varying(100) NOT NULL,
    tipo character varying(40) NOT NULL,
    ruta_referencia text NOT NULL,
    cifrado_obligatorio boolean DEFAULT true NOT NULL,
    inmutable boolean DEFAULT false NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT destinos_backup_tipo_check CHECK (((tipo)::text = ANY ((ARRAY['LOCAL'::character varying, 'NAS'::character varying, 'S3'::character varying, 'GCS'::character varying, 'AZURE_BLOB'::character varying, 'SERVIDOR_REMOTO'::character varying, 'OTRO'::character varying])::text[])))
);


ALTER TABLE ops.destinos_backup OWNER TO postgres;

--
-- Name: destinos_backup_id_destino_seq; Type: SEQUENCE; Schema: ops; Owner: postgres
--

CREATE SEQUENCE ops.destinos_backup_id_destino_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ops.destinos_backup_id_destino_seq OWNER TO postgres;

--
-- Name: destinos_backup_id_destino_seq; Type: SEQUENCE OWNED BY; Schema: ops; Owner: postgres
--

ALTER SEQUENCE ops.destinos_backup_id_destino_seq OWNED BY ops.destinos_backup.id_destino;


--
-- Name: estado_replicacion; Type: TABLE; Schema: ops; Owner: postgres
--

CREATE TABLE ops.estado_replicacion (
    id_estado bigint NOT NULL,
    id_nodo integer NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    estado character varying(30) NOT NULL,
    lag_segundos integer,
    wal_lsn text,
    observacion text,
    CONSTRAINT estado_replicacion_estado_check CHECK (((estado)::text = ANY ((ARRAY['OK'::character varying, 'RETRASO'::character varying, 'CAIDO'::character varying, 'DESCONOCIDO'::character varying])::text[])))
);


ALTER TABLE ops.estado_replicacion OWNER TO postgres;

--
-- Name: estado_replicacion_id_estado_seq; Type: SEQUENCE; Schema: ops; Owner: postgres
--

CREATE SEQUENCE ops.estado_replicacion_id_estado_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ops.estado_replicacion_id_estado_seq OWNER TO postgres;

--
-- Name: estado_replicacion_id_estado_seq; Type: SEQUENCE OWNED BY; Schema: ops; Owner: postgres
--

ALTER SEQUENCE ops.estado_replicacion_id_estado_seq OWNED BY ops.estado_replicacion.id_estado;


--
-- Name: ha_nodos; Type: TABLE; Schema: ops; Owner: postgres
--

CREATE TABLE ops.ha_nodos (
    id_nodo integer NOT NULL,
    nombre character varying(100) NOT NULL,
    tipo character varying(30) NOT NULL,
    host_referencia text NOT NULL,
    puerto integer DEFAULT 5432 NOT NULL,
    prioridad_failover integer DEFAULT 100 NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    descripcion text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ha_nodos_tipo_check CHECK (((tipo)::text = ANY ((ARRAY['PRIMARIO'::character varying, 'REPLICA'::character varying, 'BACKUP'::character varying, 'ANALITICA'::character varying])::text[])))
);


ALTER TABLE ops.ha_nodos OWNER TO postgres;

--
-- Name: ha_nodos_id_nodo_seq; Type: SEQUENCE; Schema: ops; Owner: postgres
--

CREATE SEQUENCE ops.ha_nodos_id_nodo_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ops.ha_nodos_id_nodo_seq OWNER TO postgres;

--
-- Name: ha_nodos_id_nodo_seq; Type: SEQUENCE OWNED BY; Schema: ops; Owner: postgres
--

ALTER SEQUENCE ops.ha_nodos_id_nodo_seq OWNED BY ops.ha_nodos.id_nodo;


--
-- Name: politicas_retencion_backup_id_politica_seq; Type: SEQUENCE; Schema: ops; Owner: postgres
--

CREATE SEQUENCE ops.politicas_retencion_backup_id_politica_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE ops.politicas_retencion_backup_id_politica_seq OWNER TO postgres;

--
-- Name: politicas_retencion_backup_id_politica_seq; Type: SEQUENCE OWNED BY; Schema: ops; Owner: postgres
--

ALTER SEQUENCE ops.politicas_retencion_backup_id_politica_seq OWNED BY ops.politicas_retencion_backup.id_politica;


--
-- Name: pruebas_restauracion_empresarial; Type: TABLE; Schema: ops; Owner: postgres
--

CREATE TABLE ops.pruebas_restauracion_empresarial (
    id_prueba uuid DEFAULT gen_random_uuid() NOT NULL,
    id_backup uuid,
    ambiente_destino character varying(40) DEFAULT 'RESPALDO'::character varying NOT NULL,
    fecha_inicio timestamp with time zone DEFAULT now() NOT NULL,
    fecha_fin timestamp with time zone,
    exitoso boolean,
    rpo_minutos integer,
    rto_minutos integer,
    verificacion_hash text,
    observacion text,
    probado_por text DEFAULT CURRENT_USER
);


ALTER TABLE ops.pruebas_restauracion_empresarial OWNER TO postgres;

--
-- Name: v_estado_backups; Type: VIEW; Schema: ops; Owner: postgres
--

CREATE VIEW ops.v_estado_backups AS
 SELECT p.nombre AS politica,
    p.tipo,
    p.frecuencia,
    p.retencion_dias,
    b.id_backup,
    b.iniciado_en,
    b.finalizado_en,
    b.estado,
    b.ubicacion,
    b.hash_sha256,
    b.ejecutado_por
   FROM (ops.backup_politicas p
     LEFT JOIN LATERAL ( SELECT b_1.id_backup,
            b_1.id_politica,
            b_1.tipo,
            b_1.iniciado_en,
            b_1.finalizado_en,
            b_1.ubicacion,
            b_1.cifrado,
            b_1.comprimido,
            b_1.hash_sha256,
            b_1.tamano_bytes,
            b_1.estado,
            b_1.mensaje,
            b_1.ejecutado_por
           FROM ops.backup_ejecuciones b_1
          WHERE ((b_1.id_politica = p.id_politica) OR ((b_1.tipo)::text = (p.tipo)::text))
          ORDER BY b_1.iniciado_en DESC
         LIMIT 1) b ON (true));


ALTER VIEW ops.v_estado_backups OWNER TO postgres;

--
-- Name: v_estado_ha_actual; Type: VIEW; Schema: ops; Owner: postgres
--

CREATE VIEW ops.v_estado_ha_actual AS
 SELECT DISTINCT ON (n.id_nodo) n.nombre,
    n.tipo,
    n.host_referencia,
    n.prioridad_failover,
    e.fecha AS ultima_revision,
    COALESCE(e.estado, 'DESCONOCIDO'::character varying) AS estado,
    e.lag_segundos,
        CASE
            WHEN (((e.estado)::text = 'OK'::text) AND (COALESCE(e.lag_segundos, 0) <= 60)) THEN 'SALUDABLE'::text
            WHEN (((e.estado)::text = 'OK'::text) AND (COALESCE(e.lag_segundos, 0) > 60)) THEN 'REVISAR_RETRASO'::text
            WHEN (e.estado IS NULL) THEN 'SIN_DATOS'::text
            ELSE 'CRITICO'::text
        END AS evaluacion
   FROM (ops.ha_nodos n
     LEFT JOIN ops.estado_replicacion e ON ((e.id_nodo = n.id_nodo)))
  WHERE (n.activo = true)
  ORDER BY n.id_nodo, e.fecha DESC NULLS LAST;


ALTER VIEW ops.v_estado_ha_actual OWNER TO postgres;

--
-- Name: anonimizaciones; Type: TABLE; Schema: privacy; Owner: postgres
--

CREATE TABLE privacy.anonimizaciones (
    id_anonimizacion uuid DEFAULT gen_random_uuid() NOT NULL,
    id_cliente uuid,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    ejecutado_por text DEFAULT CURRENT_USER,
    motivo text NOT NULL,
    hash_cliente text NOT NULL,
    observacion text
);


ALTER TABLE privacy.anonimizaciones OWNER TO postgres;

--
-- Name: politicas_retencion_datos; Type: TABLE; Schema: privacy; Owner: postgres
--

CREATE TABLE privacy.politicas_retencion_datos (
    id_politica integer NOT NULL,
    esquema text NOT NULL,
    tabla text NOT NULL,
    tipo_dato character varying(80) NOT NULL,
    conservar_dias integer NOT NULL,
    accion character varying(30) NOT NULL,
    descripcion text NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    CONSTRAINT politicas_retencion_datos_accion_check CHECK (((accion)::text = ANY ((ARRAY['CONSERVAR'::character varying, 'ANONIMIZAR'::character varying, 'ELIMINAR_LOGICO'::character varying, 'ARCHIVAR'::character varying])::text[]))),
    CONSTRAINT politicas_retencion_datos_conservar_dias_check CHECK ((conservar_dias > 0))
);


ALTER TABLE privacy.politicas_retencion_datos OWNER TO postgres;

--
-- Name: politicas_retencion_datos_id_politica_seq; Type: SEQUENCE; Schema: privacy; Owner: postgres
--

CREATE SEQUENCE privacy.politicas_retencion_datos_id_politica_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE privacy.politicas_retencion_datos_id_politica_seq OWNER TO postgres;

--
-- Name: politicas_retencion_datos_id_politica_seq; Type: SEQUENCE OWNED BY; Schema: privacy; Owner: postgres
--

ALTER SEQUENCE privacy.politicas_retencion_datos_id_politica_seq OWNED BY privacy.politicas_retencion_datos.id_politica;


--
-- Name: solicitudes_privacidad; Type: TABLE; Schema: privacy; Owner: postgres
--

CREATE TABLE privacy.solicitudes_privacidad (
    id_solicitud uuid DEFAULT gen_random_uuid() NOT NULL,
    id_cliente uuid,
    tipo character varying(40) NOT NULL,
    estado character varying(30) DEFAULT 'PENDIENTE'::character varying NOT NULL,
    motivo text,
    solicitado_por text DEFAULT CURRENT_USER,
    fecha_solicitud timestamp with time zone DEFAULT now() NOT NULL,
    fecha_resolucion timestamp with time zone,
    resolucion text,
    CONSTRAINT solicitudes_privacidad_estado_check CHECK (((estado)::text = ANY ((ARRAY['PENDIENTE'::character varying, 'EN_REVISION'::character varying, 'APROBADA'::character varying, 'RECHAZADA'::character varying, 'EJECUTADA'::character varying])::text[]))),
    CONSTRAINT solicitudes_privacidad_tipo_check CHECK (((tipo)::text = ANY ((ARRAY['ACCESO'::character varying, 'RECTIFICACION'::character varying, 'ANONIMIZACION'::character varying, 'ELIMINACION_LOGICA'::character varying, 'OPOSICION'::character varying])::text[])))
);


ALTER TABLE privacy.solicitudes_privacidad OWNER TO postgres;

--
-- Name: v_matriz_retencion; Type: VIEW; Schema: privacy; Owner: postgres
--

CREATE VIEW privacy.v_matriz_retencion AS
 SELECT esquema,
    tabla,
    tipo_dato,
    conservar_dias,
    accion,
    descripcion,
    activo
   FROM privacy.politicas_retencion_datos
  ORDER BY esquema, tabla, tipo_dato;


ALTER VIEW privacy.v_matriz_retencion OWNER TO postgres;

--
-- Name: ejecuciones_pruebas; Type: TABLE; Schema: qa; Owner: postgres
--

CREATE TABLE qa.ejecuciones_pruebas (
    id_ejecucion uuid DEFAULT gen_random_uuid() NOT NULL,
    id_prueba integer NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    ejecutado_por text DEFAULT CURRENT_USER,
    resultado character varying(30) NOT NULL,
    evidencia text,
    observacion text,
    CONSTRAINT ejecuciones_pruebas_resultado_check CHECK (((resultado)::text = ANY ((ARRAY['APROBADA'::character varying, 'FALLIDA'::character varying, 'NO_EJECUTADA'::character varying, 'NO_APLICA'::character varying])::text[])))
);


ALTER TABLE qa.ejecuciones_pruebas OWNER TO postgres;

--
-- Name: pruebas_seguridad; Type: TABLE; Schema: qa; Owner: postgres
--

CREATE TABLE qa.pruebas_seguridad (
    id_prueba integer NOT NULL,
    codigo character varying(40) NOT NULL,
    categoria character varying(80) NOT NULL,
    nombre character varying(160) NOT NULL,
    descripcion text NOT NULL,
    resultado_esperado text NOT NULL,
    criticidad character varying(20) NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    CONSTRAINT pruebas_seguridad_criticidad_check CHECK (((criticidad)::text = ANY ((ARRAY['BAJA'::character varying, 'MEDIA'::character varying, 'ALTA'::character varying, 'CRITICA'::character varying])::text[])))
);


ALTER TABLE qa.pruebas_seguridad OWNER TO postgres;

--
-- Name: pruebas_seguridad_id_prueba_seq; Type: SEQUENCE; Schema: qa; Owner: postgres
--

CREATE SEQUENCE qa.pruebas_seguridad_id_prueba_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE qa.pruebas_seguridad_id_prueba_seq OWNER TO postgres;

--
-- Name: pruebas_seguridad_id_prueba_seq; Type: SEQUENCE OWNED BY; Schema: qa; Owner: postgres
--

ALTER SEQUENCE qa.pruebas_seguridad_id_prueba_seq OWNED BY qa.pruebas_seguridad.id_prueba;


--
-- Name: v_estado_pruebas_seguridad; Type: VIEW; Schema: qa; Owner: postgres
--

CREATE VIEW qa.v_estado_pruebas_seguridad AS
 SELECT DISTINCT ON (p.id_prueba) p.codigo,
    p.categoria,
    p.nombre,
    p.criticidad,
    e.fecha AS ultima_ejecucion,
    COALESCE(e.resultado, 'NO_EJECUTADA'::character varying) AS ultimo_resultado,
    e.evidencia,
    e.observacion
   FROM (qa.pruebas_seguridad p
     LEFT JOIN qa.ejecuciones_pruebas e ON ((e.id_prueba = p.id_prueba)))
  WHERE (p.activo = true)
  ORDER BY p.id_prueba, e.fecha DESC NULLS LAST;


ALTER VIEW qa.v_estado_pruebas_seguridad OWNER TO postgres;

--
-- Name: reportes_generados; Type: TABLE; Schema: rpt; Owner: postgres
--

CREATE TABLE rpt.reportes_generados (
    id_reporte uuid DEFAULT gen_random_uuid() NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    tipo character varying(80) NOT NULL,
    formato character varying(20) DEFAULT 'PDF'::character varying NOT NULL,
    parametros jsonb DEFAULT '{}'::jsonb NOT NULL,
    generado_por uuid,
    usuario_app text DEFAULT sec.current_username(),
    rol_app text DEFAULT sec.current_rol(),
    id_sucursal integer DEFAULT sec.current_sucursal_id(),
    confidencial boolean DEFAULT true NOT NULL,
    hash_reporte text,
    observacion text,
    CONSTRAINT reportes_generados_formato_check CHECK (((formato)::text = ANY ((ARRAY['PDF'::character varying, 'EXCEL'::character varying, 'CSV'::character varying, 'IMPRESION'::character varying])::text[])))
);


ALTER TABLE rpt.reportes_generados OWNER TO postgres;

--
-- Name: v_reporte_alertas_ia; Type: VIEW; Schema: rpt; Owner: postgres
--

CREATE VIEW rpt.v_reporte_alertas_ia AS
 SELECT 'SEGURIDAD'::text AS categoria,
    alertas_seguridad.fecha,
    alertas_seguridad.severidad AS nivel,
    alertas_seguridad.tipo,
    alertas_seguridad.descripcion,
    alertas_seguridad.id_sucursal,
    alertas_seguridad.id_usuario,
    alertas_seguridad.id_venta,
    alertas_seguridad.atendida
   FROM ai.alertas_seguridad
UNION ALL
 SELECT 'NEGOCIO'::text AS categoria,
    alertas_negocio.fecha,
    alertas_negocio.prioridad AS nivel,
    alertas_negocio.tipo,
    alertas_negocio.descripcion,
    alertas_negocio.id_sucursal,
    NULL::uuid AS id_usuario,
    NULL::uuid AS id_venta,
    alertas_negocio.atendida
   FROM ai.alertas_negocio;


ALTER VIEW rpt.v_reporte_alertas_ia OWNER TO postgres;

--
-- Name: v_reporte_cumplimiento_seguridad; Type: VIEW; Schema: rpt; Owner: postgres
--

CREATE VIEW rpt.v_reporte_cumplimiento_seguridad AS
 SELECT categoria,
    codigo,
    nombre,
    nivel_criticidad,
    estado,
    responsable,
    evidencia,
    updated_at
   FROM gov.controles_seguridad c
  ORDER BY
        CASE nivel_criticidad
            WHEN 'CRITICO'::text THEN 1
            WHEN 'ALTO'::text THEN 2
            WHEN 'MEDIO'::text THEN 3
            ELSE 4
        END, categoria, codigo;


ALTER VIEW rpt.v_reporte_cumplimiento_seguridad OWNER TO postgres;

--
-- Name: v_reporte_ha_backups; Type: VIEW; Schema: rpt; Owner: postgres
--

CREATE VIEW rpt.v_reporte_ha_backups AS
 SELECT 'HA'::text AS seccion,
    v_estado_ha_actual.nombre AS elemento,
    (v_estado_ha_actual.estado)::text AS estado,
    v_estado_ha_actual.evaluacion AS detalle,
    v_estado_ha_actual.ultima_revision AS fecha
   FROM ops.v_estado_ha_actual
UNION ALL
 SELECT 'BACKUP'::text AS seccion,
    v_cumplimiento_backup_empresarial.politica AS elemento,
    v_cumplimiento_backup_empresarial.estado,
    ('copias_en_retencion='::text || v_cumplimiento_backup_empresarial.copias_en_retencion) AS detalle,
    now() AS fecha
   FROM ops.v_cumplimiento_backup_empresarial;


ALTER VIEW rpt.v_reporte_ha_backups OWNER TO postgres;

--
-- Name: v_reporte_inventario_critico; Type: VIEW; Schema: rpt; Owner: postgres
--

CREATE VIEW rpt.v_reporte_inventario_critico WITH (security_invoker='true') AS
 SELECT s.nombre AS sucursal,
    p.codigo_barra,
    p.nombre AS producto,
    i.stock_actual,
    i.stock_minimo,
    i.stock_maximo,
        CASE
            WHEN (i.stock_actual = (0)::numeric) THEN 'SIN_STOCK'::text
            WHEN (i.stock_actual <= i.stock_minimo) THEN 'CRITICO'::text
            WHEN (i.stock_actual <= (i.stock_minimo * 1.5)) THEN 'BAJO'::text
            ELSE 'NORMAL'::text
        END AS estado_stock
   FROM ((app.inventario i
     JOIN app.sucursales s ON ((s.id_sucursal = i.id_sucursal)))
     JOIN app.productos p ON ((p.id_producto = i.id_producto)));


ALTER VIEW rpt.v_reporte_inventario_critico OWNER TO postgres;

--
-- Name: v_reporte_monitoreo_seguridad; Type: VIEW; Schema: rpt; Owner: postgres
--

CREATE VIEW rpt.v_reporte_monitoreo_seguridad AS
 SELECT indicador,
    valor,
    unidad,
    actualizado
   FROM mon.v_dashboard_seguridad_operativa;


ALTER VIEW rpt.v_reporte_monitoreo_seguridad OWNER TO postgres;

--
-- Name: v_reporte_privacidad_retencion; Type: VIEW; Schema: rpt; Owner: postgres
--

CREATE VIEW rpt.v_reporte_privacidad_retencion AS
 SELECT esquema,
    tabla,
    tipo_dato,
    conservar_dias,
    accion,
    descripcion
   FROM privacy.politicas_retencion_datos
  WHERE (activo = true)
  ORDER BY esquema, tabla;


ALTER VIEW rpt.v_reporte_privacidad_retencion OWNER TO postgres;

--
-- Name: v_reporte_seguridad; Type: VIEW; Schema: rpt; Owner: postgres
--

CREATE VIEW rpt.v_reporte_seguridad AS
 SELECT date(fecha) AS fecha,
    username,
    ip,
    count(*) FILTER (WHERE (exito = true)) AS logins_correctos,
    count(*) FILTER (WHERE (exito = false)) AS logins_fallidos,
    max(fecha) AS ultimo_intento
   FROM audit.login_intentos
  GROUP BY (date(fecha)), username, ip;


ALTER VIEW rpt.v_reporte_seguridad OWNER TO postgres;

--
-- Name: v_reporte_ventas_diarias; Type: VIEW; Schema: rpt; Owner: postgres
--

CREATE VIEW rpt.v_reporte_ventas_diarias WITH (security_invoker='true') AS
 SELECT date(v.fecha) AS fecha,
    s.nombre AS sucursal,
    count(*) AS cantidad_ventas,
    sum(v.subtotal) AS subtotal,
    sum(v.descuento) AS descuentos,
    sum(v.impuesto) AS impuestos,
    sum(v.total) AS total_vendido
   FROM (app.ventas v
     JOIN app.sucursales s ON ((s.id_sucursal = v.id_sucursal)))
  WHERE ((v.estado)::text = 'COMPLETADA'::text)
  GROUP BY (date(v.fecha)), s.nombre;


ALTER VIEW rpt.v_reporte_ventas_diarias OWNER TO postgres;

--
-- Name: configuracion_seguridad; Type: TABLE; Schema: sec; Owner: postgres
--

CREATE TABLE sec.configuracion_seguridad (
    clave character varying(80) NOT NULL,
    valor text NOT NULL,
    descripcion text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    requiere_tls boolean DEFAULT false NOT NULL,
    entorno character varying(30) DEFAULT 'DESARROLLO'::character varying NOT NULL
);


ALTER TABLE sec.configuracion_seguridad OWNER TO postgres;

--
-- Name: horarios_acceso; Type: TABLE; Schema: sec; Owner: postgres
--

CREATE TABLE sec.horarios_acceso (
    id_horario bigint NOT NULL,
    rol character varying(50) NOT NULL,
    dia_semana integer NOT NULL,
    hora_inicio time without time zone NOT NULL,
    hora_fin time without time zone NOT NULL,
    permitido boolean DEFAULT true NOT NULL,
    descripcion text,
    CONSTRAINT horarios_acceso_dia_semana_check CHECK (((dia_semana >= 0) AND (dia_semana <= 6)))
);


ALTER TABLE sec.horarios_acceso OWNER TO postgres;

--
-- Name: horarios_acceso_id_horario_seq; Type: SEQUENCE; Schema: sec; Owner: postgres
--

CREATE SEQUENCE sec.horarios_acceso_id_horario_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE sec.horarios_acceso_id_horario_seq OWNER TO postgres;

--
-- Name: horarios_acceso_id_horario_seq; Type: SEQUENCE OWNED BY; Schema: sec; Owner: postgres
--

ALTER SEQUENCE sec.horarios_acceso_id_horario_seq OWNED BY sec.horarios_acceso.id_horario;


--
-- Name: ip_bloqueadas_id_bloqueo_seq; Type: SEQUENCE; Schema: sec; Owner: postgres
--

CREATE SEQUENCE sec.ip_bloqueadas_id_bloqueo_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE sec.ip_bloqueadas_id_bloqueo_seq OWNER TO postgres;

--
-- Name: ip_bloqueadas_id_bloqueo_seq; Type: SEQUENCE OWNED BY; Schema: sec; Owner: postgres
--

ALTER SEQUENCE sec.ip_bloqueadas_id_bloqueo_seq OWNED BY sec.ip_bloqueadas.id_bloqueo;


--
-- Name: ip_permitidas; Type: TABLE; Schema: sec; Owner: postgres
--

CREATE TABLE sec.ip_permitidas (
    id_ip bigint NOT NULL,
    red cidr NOT NULL,
    descripcion text,
    rol character varying(50),
    id_sucursal integer,
    activa boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE sec.ip_permitidas OWNER TO postgres;

--
-- Name: ip_permitidas_id_ip_seq; Type: SEQUENCE; Schema: sec; Owner: postgres
--

CREATE SEQUENCE sec.ip_permitidas_id_ip_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE sec.ip_permitidas_id_ip_seq OWNER TO postgres;

--
-- Name: ip_permitidas_id_ip_seq; Type: SEQUENCE OWNED BY; Schema: sec; Owner: postgres
--

ALTER SEQUENCE sec.ip_permitidas_id_ip_seq OWNED BY sec.ip_permitidas.id_ip;


--
-- Name: password_historial; Type: TABLE; Schema: sec; Owner: postgres
--

CREATE TABLE sec.password_historial (
    id_historial bigint NOT NULL,
    id_usuario uuid NOT NULL,
    password_hash text NOT NULL,
    creado_en timestamp with time zone DEFAULT now() NOT NULL
);


ALTER TABLE sec.password_historial OWNER TO postgres;

--
-- Name: password_historial_id_historial_seq; Type: SEQUENCE; Schema: sec; Owner: postgres
--

CREATE SEQUENCE sec.password_historial_id_historial_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE sec.password_historial_id_historial_seq OWNER TO postgres;

--
-- Name: password_historial_id_historial_seq; Type: SEQUENCE OWNED BY; Schema: sec; Owner: postgres
--

ALTER SEQUENCE sec.password_historial_id_historial_seq OWNED BY sec.password_historial.id_historial;


--
-- Name: politica_password; Type: TABLE; Schema: sec; Owner: postgres
--

CREATE TABLE sec.politica_password (
    id_politica smallint DEFAULT 1 NOT NULL,
    min_longitud integer DEFAULT 12 NOT NULL,
    exigir_mayuscula boolean DEFAULT true NOT NULL,
    exigir_minuscula boolean DEFAULT true NOT NULL,
    exigir_numero boolean DEFAULT true NOT NULL,
    exigir_simbolo boolean DEFAULT true NOT NULL,
    max_dias_vigencia integer DEFAULT 90 NOT NULL,
    historial_no_repetir integer DEFAULT 5 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT unica_politica CHECK ((id_politica = 1))
);


ALTER TABLE sec.politica_password OWNER TO postgres;

--
-- Name: rotaciones_secretos; Type: TABLE; Schema: sec; Owner: postgres
--

CREATE TABLE sec.rotaciones_secretos (
    id_rotacion bigint NOT NULL,
    id_secreto uuid NOT NULL,
    fecha timestamp with time zone DEFAULT now() NOT NULL,
    ejecutado_por text DEFAULT CURRENT_USER,
    motivo text NOT NULL,
    resultado character varying(30) NOT NULL,
    observacion text,
    CONSTRAINT rotaciones_secretos_resultado_check CHECK (((resultado)::text = ANY ((ARRAY['EXITOSO'::character varying, 'FALLIDO'::character varying, 'PENDIENTE'::character varying])::text[])))
);


ALTER TABLE sec.rotaciones_secretos OWNER TO postgres;

--
-- Name: rotaciones_secretos_id_rotacion_seq; Type: SEQUENCE; Schema: sec; Owner: postgres
--

CREATE SEQUENCE sec.rotaciones_secretos_id_rotacion_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE sec.rotaciones_secretos_id_rotacion_seq OWNER TO postgres;

--
-- Name: rotaciones_secretos_id_rotacion_seq; Type: SEQUENCE OWNED BY; Schema: sec; Owner: postgres
--

ALTER SEQUENCE sec.rotaciones_secretos_id_rotacion_seq OWNED BY sec.rotaciones_secretos.id_rotacion;


--
-- Name: secretos_referenciados; Type: TABLE; Schema: sec; Owner: postgres
--

CREATE TABLE sec.secretos_referenciados (
    id_secreto uuid DEFAULT gen_random_uuid() NOT NULL,
    nombre character varying(100) NOT NULL,
    proveedor character varying(60) NOT NULL,
    ruta_referencia text NOT NULL,
    descripcion text,
    rotacion_dias integer DEFAULT 90 NOT NULL,
    ultima_rotacion timestamp with time zone,
    proxima_rotacion timestamp with time zone,
    activo boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT secretos_referenciados_proveedor_check CHECK (((proveedor)::text = ANY ((ARRAY['ENV'::character varying, 'VAULT'::character varying, 'AWS_KMS'::character varying, 'AZURE_KEY_VAULT'::character varying, 'GCP_SECRET_MANAGER'::character varying, 'ARCHIVO_SEGURO'::character varying, 'OTRO'::character varying])::text[]))),
    CONSTRAINT secretos_referenciados_rotacion_dias_check CHECK ((rotacion_dias > 0))
);


ALTER TABLE sec.secretos_referenciados OWNER TO postgres;

--
-- Name: sesiones_activas; Type: TABLE; Schema: sec; Owner: postgres
--

CREATE TABLE sec.sesiones_activas (
    id_sesion uuid DEFAULT gen_random_uuid() NOT NULL,
    id_usuario uuid,
    username character varying(60),
    rol character varying(50),
    id_sucursal integer,
    ip inet,
    user_agent text,
    inicio_en timestamp with time zone DEFAULT now() NOT NULL,
    ultimo_uso_en timestamp with time zone DEFAULT now() NOT NULL,
    finalizada_en timestamp with time zone,
    estado character varying(20) DEFAULT 'ACTIVA'::character varying NOT NULL,
    CONSTRAINT sesiones_activas_estado_check CHECK (((estado)::text = ANY ((ARRAY['ACTIVA'::character varying, 'FINALIZADA'::character varying, 'EXPIRADA'::character varying, 'BLOQUEADA'::character varying])::text[])))
);


ALTER TABLE sec.sesiones_activas OWNER TO postgres;

--
-- Name: usuario_mfa; Type: TABLE; Schema: sec; Owner: postgres
--

CREATE TABLE sec.usuario_mfa (
    id_mfa bigint NOT NULL,
    id_usuario uuid NOT NULL,
    metodo character varying(30) DEFAULT 'TOTP_DEMO'::character varying NOT NULL,
    activo boolean DEFAULT false NOT NULL,
    secreto_enc bytea,
    codigo_hash text,
    codigo_expira_en timestamp with time zone,
    ultimo_uso_en timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT usuario_mfa_metodo_check CHECK (((metodo)::text = ANY ((ARRAY['TOTP_DEMO'::character varying, 'EMAIL_DEMO'::character varying, 'APP_AUTH'::character varying])::text[])))
);


ALTER TABLE sec.usuario_mfa OWNER TO postgres;

--
-- Name: usuario_mfa_id_mfa_seq; Type: SEQUENCE; Schema: sec; Owner: postgres
--

CREATE SEQUENCE sec.usuario_mfa_id_mfa_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE sec.usuario_mfa_id_mfa_seq OWNER TO postgres;

--
-- Name: usuario_mfa_id_mfa_seq; Type: SEQUENCE OWNED BY; Schema: sec; Owner: postgres
--

ALTER SEQUENCE sec.usuario_mfa_id_mfa_seq OWNED BY sec.usuario_mfa.id_mfa;


--
-- Name: v_secretos_por_rotar; Type: VIEW; Schema: sec; Owner: postgres
--

CREATE VIEW sec.v_secretos_por_rotar AS
 SELECT nombre,
    proveedor,
    ruta_referencia,
    rotacion_dias,
    ultima_rotacion,
    proxima_rotacion,
        CASE
            WHEN (proxima_rotacion IS NULL) THEN 'SIN_ROTACION'::text
            WHEN (proxima_rotacion <= now()) THEN 'VENCIDO'::text
            WHEN (proxima_rotacion <= (now() + '15 days'::interval)) THEN 'POR_VENCER'::text
            ELSE 'VIGENTE'::text
        END AS estado_rotacion
   FROM sec.secretos_referenciados
  WHERE (activo = true);


ALTER VIEW sec.v_secretos_por_rotar OWNER TO postgres;

--
-- Name: alertas_negocio id_alerta; Type: DEFAULT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.alertas_negocio ALTER COLUMN id_alerta SET DEFAULT nextval('ai.alertas_negocio_id_alerta_seq'::regclass);


--
-- Name: alertas_seguridad id_alerta; Type: DEFAULT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.alertas_seguridad ALTER COLUMN id_alerta SET DEFAULT nextval('ai.alertas_seguridad_id_alerta_seq'::regclass);


--
-- Name: prediccion_demanda id_prediccion; Type: DEFAULT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.prediccion_demanda ALTER COLUMN id_prediccion SET DEFAULT nextval('ai.prediccion_demanda_id_prediccion_seq'::regclass);


--
-- Name: predicciones_externas id_prediccion; Type: DEFAULT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.predicciones_externas ALTER COLUMN id_prediccion SET DEFAULT nextval('ai.predicciones_externas_id_prediccion_seq'::regclass);


--
-- Name: riesgos_acceso id_riesgo; Type: DEFAULT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.riesgos_acceso ALTER COLUMN id_riesgo SET DEFAULT nextval('ai.riesgos_acceso_id_riesgo_seq'::regclass);


--
-- Name: riesgos_venta id_riesgo; Type: DEFAULT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.riesgos_venta ALTER COLUMN id_riesgo SET DEFAULT nextval('ai.riesgos_venta_id_riesgo_seq'::regclass);


--
-- Name: cajas id_caja; Type: DEFAULT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.cajas ALTER COLUMN id_caja SET DEFAULT nextval('app.cajas_id_caja_seq'::regclass);


--
-- Name: categorias id_categoria; Type: DEFAULT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.categorias ALTER COLUMN id_categoria SET DEFAULT nextval('app.categorias_id_categoria_seq'::regclass);


--
-- Name: movimientos_inventario id_movimiento; Type: DEFAULT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.movimientos_inventario ALTER COLUMN id_movimiento SET DEFAULT nextval('app.movimientos_inventario_id_movimiento_seq'::regclass);


--
-- Name: productos id_producto; Type: DEFAULT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.productos ALTER COLUMN id_producto SET DEFAULT nextval('app.productos_id_producto_seq'::regclass);


--
-- Name: proveedores id_proveedor; Type: DEFAULT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.proveedores ALTER COLUMN id_proveedor SET DEFAULT nextval('app.proveedores_id_proveedor_seq'::regclass);


--
-- Name: roles id_rol; Type: DEFAULT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.roles ALTER COLUMN id_rol SET DEFAULT nextval('app.roles_id_rol_seq'::regclass);


--
-- Name: sucursales id_sucursal; Type: DEFAULT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.sucursales ALTER COLUMN id_sucursal SET DEFAULT nextval('app.sucursales_id_sucursal_seq'::regclass);


--
-- Name: venta_detalle id_detalle; Type: DEFAULT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.venta_detalle ALTER COLUMN id_detalle SET DEFAULT nextval('app.venta_detalle_id_detalle_seq'::regclass);


--
-- Name: eventos id_evento; Type: DEFAULT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.eventos ALTER COLUMN id_evento SET DEFAULT nextval('audit.eventos_id_evento_seq'::regclass);


--
-- Name: login_intentos id_login; Type: DEFAULT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.login_intentos ALTER COLUMN id_login SET DEFAULT nextval('audit.login_intentos_id_login_seq'::regclass);


--
-- Name: ambientes id_ambiente; Type: DEFAULT; Schema: gov; Owner: postgres
--

ALTER TABLE ONLY gov.ambientes ALTER COLUMN id_ambiente SET DEFAULT nextval('gov.ambientes_id_ambiente_seq'::regclass);


--
-- Name: controles_seguridad id_control; Type: DEFAULT; Schema: gov; Owner: postgres
--

ALTER TABLE ONLY gov.controles_seguridad ALTER COLUMN id_control SET DEFAULT nextval('gov.controles_seguridad_id_control_seq'::regclass);


--
-- Name: versiones_base_datos id_version; Type: DEFAULT; Schema: gov; Owner: postgres
--

ALTER TABLE ONLY gov.versiones_base_datos ALTER COLUMN id_version SET DEFAULT nextval('gov.versiones_base_datos_id_version_seq'::regclass);


--
-- Name: fuentes_externas id_fuente; Type: DEFAULT; Schema: integ; Owner: postgres
--

ALTER TABLE ONLY integ.fuentes_externas ALTER COLUMN id_fuente SET DEFAULT nextval('integ.fuentes_externas_id_fuente_seq'::regclass);


--
-- Name: sincronizaciones id_sinc; Type: DEFAULT; Schema: integ; Owner: postgres
--

ALTER TABLE ONLY integ.sincronizaciones ALTER COLUMN id_sinc SET DEFAULT nextval('integ.sincronizaciones_id_sinc_seq'::regclass);


--
-- Name: metricas_sistema id_metrica; Type: DEFAULT; Schema: mon; Owner: postgres
--

ALTER TABLE ONLY mon.metricas_sistema ALTER COLUMN id_metrica SET DEFAULT nextval('mon.metricas_sistema_id_metrica_seq'::regclass);


--
-- Name: umbral_alertas id_umbral; Type: DEFAULT; Schema: mon; Owner: postgres
--

ALTER TABLE ONLY mon.umbral_alertas ALTER COLUMN id_umbral SET DEFAULT nextval('mon.umbral_alertas_id_umbral_seq'::regclass);


--
-- Name: backup_politicas id_politica; Type: DEFAULT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.backup_politicas ALTER COLUMN id_politica SET DEFAULT nextval('ops.backup_politicas_id_politica_seq'::regclass);


--
-- Name: backup_verificaciones id_verificacion; Type: DEFAULT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.backup_verificaciones ALTER COLUMN id_verificacion SET DEFAULT nextval('ops.backup_verificaciones_id_verificacion_seq'::regclass);


--
-- Name: destinos_backup id_destino; Type: DEFAULT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.destinos_backup ALTER COLUMN id_destino SET DEFAULT nextval('ops.destinos_backup_id_destino_seq'::regclass);


--
-- Name: estado_replicacion id_estado; Type: DEFAULT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.estado_replicacion ALTER COLUMN id_estado SET DEFAULT nextval('ops.estado_replicacion_id_estado_seq'::regclass);


--
-- Name: ha_nodos id_nodo; Type: DEFAULT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.ha_nodos ALTER COLUMN id_nodo SET DEFAULT nextval('ops.ha_nodos_id_nodo_seq'::regclass);


--
-- Name: politicas_retencion_backup id_politica; Type: DEFAULT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.politicas_retencion_backup ALTER COLUMN id_politica SET DEFAULT nextval('ops.politicas_retencion_backup_id_politica_seq'::regclass);


--
-- Name: politicas_retencion_datos id_politica; Type: DEFAULT; Schema: privacy; Owner: postgres
--

ALTER TABLE ONLY privacy.politicas_retencion_datos ALTER COLUMN id_politica SET DEFAULT nextval('privacy.politicas_retencion_datos_id_politica_seq'::regclass);


--
-- Name: pruebas_seguridad id_prueba; Type: DEFAULT; Schema: qa; Owner: postgres
--

ALTER TABLE ONLY qa.pruebas_seguridad ALTER COLUMN id_prueba SET DEFAULT nextval('qa.pruebas_seguridad_id_prueba_seq'::regclass);


--
-- Name: horarios_acceso id_horario; Type: DEFAULT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.horarios_acceso ALTER COLUMN id_horario SET DEFAULT nextval('sec.horarios_acceso_id_horario_seq'::regclass);


--
-- Name: ip_bloqueadas id_bloqueo; Type: DEFAULT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.ip_bloqueadas ALTER COLUMN id_bloqueo SET DEFAULT nextval('sec.ip_bloqueadas_id_bloqueo_seq'::regclass);


--
-- Name: ip_permitidas id_ip; Type: DEFAULT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.ip_permitidas ALTER COLUMN id_ip SET DEFAULT nextval('sec.ip_permitidas_id_ip_seq'::regclass);


--
-- Name: password_historial id_historial; Type: DEFAULT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.password_historial ALTER COLUMN id_historial SET DEFAULT nextval('sec.password_historial_id_historial_seq'::regclass);


--
-- Name: rotaciones_secretos id_rotacion; Type: DEFAULT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.rotaciones_secretos ALTER COLUMN id_rotacion SET DEFAULT nextval('sec.rotaciones_secretos_id_rotacion_seq'::regclass);


--
-- Name: usuario_mfa id_mfa; Type: DEFAULT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.usuario_mfa ALTER COLUMN id_mfa SET DEFAULT nextval('sec.usuario_mfa_id_mfa_seq'::regclass);


--
-- Data for Name: alertas_negocio; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.alertas_negocio (id_alerta, fecha, tipo, descripcion, id_sucursal, id_producto, prioridad, atendida) FROM stdin;
\.


--
-- Data for Name: alertas_seguridad; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.alertas_seguridad (id_alerta, fecha, severidad, tipo, descripcion, id_sucursal, id_usuario, id_venta, atendida, atendida_por, atendida_en) FROM stdin;
1	2026-06-11 11:51:42.115306-04	CRITICA	ACCESO_SOSPECHOSO	IA detectó intento de acceso sospechoso. Usuario=admin, IP=127.0.0.1/32, riesgo=95, motivo=IP no permitida o bloqueada	\N	d59131e8-889f-4620-a173-69299bf7ce0e	\N	f	\N	\N
2	2026-06-12 00:15:04.478586-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 0:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	0c18bf8e-324c-4596-afc8-92dc450cbd44	f	\N	\N
3	2026-06-12 00:15:23.356919-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 0:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	f	\N	\N
4	2026-06-12 00:17:16.78786-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 0:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	277991f7-2ca7-43e7-856f-a411f5d45d0e	f	\N	\N
5	2026-06-12 00:20:39.015181-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 0:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	f	\N	\N
6	2026-06-12 00:26:06.580766-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 0:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	090ae236-2aa4-45e8-9212-388cfc782aee	f	\N	\N
7	2026-06-12 00:26:14.147878-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 0:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	dc0b8cbf-2727-4975-a001-f4010a889f68	f	\N	\N
8	2026-06-12 00:30:31.148449-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 0:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	8b4e043f-50b1-415d-8e7f-a4b31858fffc	f	\N	\N
9	2026-06-12 00:31:02.251429-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 0:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	be798220-758b-43c5-9546-5149d40275a7	f	\N	\N
10	2026-06-12 00:31:21.260166-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 0:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	1c5ea7d4-ee25-4163-af2c-de5d8f59bb46	f	\N	\N
11	2026-06-12 23:12:11.298565-04	ALTA	ACCESO_SOSPECHOSO	IA detectó intento de acceso sospechoso. Usuario=cajero_centro, IP=127.0.0.1/32, riesgo=70, motivo=Fuera de horario permitido	1	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	\N	f	\N	\N
12	2026-06-12 23:12:22.078202-04	ALTA	ACCESO_SOSPECHOSO	IA detectó intento de acceso sospechoso. Usuario=cajero_centro, IP=127.0.0.1/32, riesgo=70, motivo=Fuera de horario permitido	1	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	\N	f	\N	\N
13	2026-06-12 23:14:38.359105-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 23:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	56932c98-e4c8-4aed-98c5-bd583d7a038c	f	\N	\N
14	2026-06-12 23:17:45.042809-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 23:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	d49d8c29-7795-41d3-98a4-45241f33fb8a	f	\N	\N
15	2026-06-12 23:22:06.840968-04	ALTA	ACCESO_SOSPECHOSO	IA detectó intento de acceso sospechoso. Usuario=cajero_elalto, IP=127.0.0.1/32, riesgo=70, motivo=Fuera de horario permitido	3	9f5f2051-1a46-4431-99aa-c3b44ec53811	\N	f	\N	\N
16	2026-06-12 23:23:14.248966-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 23:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	d3d6f4e6-1902-44c3-b708-835e8a702b51	f	\N	\N
17	2026-06-12 23:24:22.002705-04	MEDIA	VENTA_FUERA_DE_HORARIO	Venta registrada fuera del horario normal. Hora: 23:00.	1	d59131e8-889f-4620-a173-69299bf7ce0e	800651ca-35da-47ca-8c3a-9440a5d16d86	f	\N	\N
18	2026-06-12 23:25:37.559841-04	ALTA	ACCESO_SOSPECHOSO	IA detectó intento de acceso sospechoso. Usuario=gerente, IP=127.0.0.1/32, riesgo=70, motivo=Fuera de horario permitido	\N	220bcdac-89f8-4e8b-b911-75f9bbabe9ff	\N	f	\N	\N
19	2026-06-12 23:26:06.237673-04	ALTA	ACCESO_SOSPECHOSO	IA detectó intento de acceso sospechoso. Usuario=auditor, IP=127.0.0.1/32, riesgo=70, motivo=Fuera de horario permitido	\N	8288ec0e-3c6d-43ba-8bee-765a8419883e	\N	f	\N	\N
20	2026-06-12 23:26:19.282617-04	ALTA	ACCESO_SOSPECHOSO	IA detectó intento de acceso sospechoso. Usuario=almacen_centro, IP=127.0.0.1/32, riesgo=70, motivo=Fuera de horario permitido	1	9a733efa-12a0-4f43-a560-aebf811dc11a	\N	f	\N	\N
21	2026-06-13 16:11:31.932936-04	ALTA	ACCESO_SOSPECHOSO	IA detectó intento de acceso sospechoso. Usuario=auditor, IP=127.0.0.1/32, riesgo=70, motivo=Fuera de horario permitido	\N	8288ec0e-3c6d-43ba-8bee-765a8419883e	\N	f	\N	\N
22	2026-06-13 16:11:43.967839-04	ALTA	ACCESO_SOSPECHOSO	IA detectó intento de acceso sospechoso. Usuario=auditor, IP=127.0.0.1/32, riesgo=70, motivo=Fuera de horario permitido	\N	8288ec0e-3c6d-43ba-8bee-765a8419883e	\N	f	\N	\N
\.


--
-- Data for Name: entrenamientos_modelo; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.entrenamientos_modelo (id_entrenamiento, id_modelo, fecha_inicio, fecha_fin, dataset_desde, dataset_hasta, metricas, estado, observacion) FROM stdin;
\.


--
-- Data for Name: features_venta; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.features_venta (id_venta, id_sucursal, id_cajero, fecha, hora, dia_semana, total, descuento_pct, cantidad_items, promedio_sucursal, desviacion_sucursal, zscore_total, fuera_horario, features_json, created_at) FROM stdin;
\.


--
-- Data for Name: feedback_predicciones; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.feedback_predicciones (id_feedback, id_prediccion, fecha, revisado_por, etiqueta_real, comentario) FROM stdin;
\.


--
-- Data for Name: modelos_ia; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.modelos_ia (id_modelo, nombre, tipo, version, proveedor, endpoint_referencia, descripcion, activo, umbral_bajo, umbral_medio, umbral_alto, created_at) FROM stdin;
15e22fb9-73cd-4873-b626-4b899152fd50	SQL Risk Engine - Ventas	FRAUDE_VENTAS	2.0	SQL_RULES	\N	Motor de reglas explicable para detectar ventas anómalas.	t	30.00	60.00	80.00	2026-06-11 11:51:06.85233-04
350b354f-5925-4458-85cb-f53a4540bacb	External Fraud Model	FRAUDE_VENTAS	1.0	PYTHON_XGBOOST	https://ia-interna.local/fraud-score	Modelo externo sugerido para puntaje de fraude de ventas.	t	30.00	60.00	85.00	2026-06-11 11:51:06.85233-04
576f794b-027e-42a6-95f9-129f3bdc773e	External Demand Forecast	DEMANDA	1.0	PROPHET	https://ia-interna.local/demand-forecast	Modelo externo sugerido para predicción de demanda por sucursal y producto.	t	30.00	60.00	80.00	2026-06-11 11:51:06.85233-04
6215f1fb-1042-4fd6-82f9-7c7c0cb75766	SQL Login Anomaly Engine	ACCESO_ANOMALO	2.0	SQL_RULES	\N	Motor explicable para intentos de acceso sospechosos.	t	30.00	60.00	80.00	2026-06-11 11:51:06.85233-04
87f25c3b-7053-40fd-83a7-3046d2c834b9	Gerencial Assistant	CHATBOT_GERENCIAL	1.0	LLM	https://ia-interna.local/assistant	Asistente gerencial conectado a reportes seguros, sin exponer datos sensibles.	t	30.00	60.00	80.00	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: prediccion_demanda; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.prediccion_demanda (id_prediccion, fecha_generacion, id_sucursal, id_producto, dias_analizados, cantidad_estimada, metodo, observacion) FROM stdin;
\.


--
-- Data for Name: predicciones_externas; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.predicciones_externas (id_prediccion, fecha, modelo, modulo, entrada, salida, confianza) FROM stdin;
\.


--
-- Data for Name: predicciones_modelo; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.predicciones_modelo (id_prediccion, id_modelo, entidad_tipo, entidad_id, fecha, score, nivel, explicacion, accion_recomendada, estado) FROM stdin;
\.


--
-- Data for Name: resultados_modelo_externo; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.resultados_modelo_externo (id_resultado, id_solicitud, fecha, respuesta, score, nivel, explicacion) FROM stdin;
\.


--
-- Data for Name: riesgos_acceso; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.riesgos_acceso (id_riesgo, fecha, username, id_usuario, rol, id_sucursal, ip, user_agent, riesgo, severidad, factores, accion_tomada) FROM stdin;
1	2026-06-11 11:51:42.115306-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	pgAdmin	95.00	CRITICA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": true, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	BLOQUEO_IP_TEMPORAL+BLOQUEO_USUARIO
2	2026-06-11 11:56:37.556151-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	pgAdmin	16.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 1, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 1}	LOGIN_PERMITIDO
3	2026-06-11 12:41:39.433925-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Backend Test	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
4	2026-06-11 18:02:40.147486-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
5	2026-06-11 18:03:01.276049-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
6	2026-06-11 18:23:21.075883-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
7	2026-06-11 18:36:10.286472-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
8	2026-06-11 18:36:36.750169-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
9	2026-06-11 18:36:38.602283-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
10	2026-06-11 19:14:23.349919-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
11	2026-06-11 19:21:57.627451-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
12	2026-06-11 19:24:49.495312-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
13	2026-06-11 19:24:53.334347-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
14	2026-06-11 19:26:33.40348-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
15	2026-06-11 19:26:35.190435-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
16	2026-06-11 19:33:10.115032-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
17	2026-06-11 21:05:54.459467-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
18	2026-06-11 22:32:17.457506-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
19	2026-06-11 23:26:45.051914-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
20	2026-06-12 08:40:57.947466-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
21	2026-06-12 08:41:03.25697-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
22	2026-06-12 10:55:33.85142-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Backend Test	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
23	2026-06-12 10:59:41.212714-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Backend Test	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
24	2026-06-12 12:07:18.11714-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
25	2026-06-12 15:22:29.395295-04	cajeto_sur	\N	\N	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	REGISTRAR
26	2026-06-12 15:22:37.94519-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	6.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 1, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
27	2026-06-12 16:25:15.888115-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
28	2026-06-12 16:26:00.661065-04	gerente	220bcdac-89f8-4e8b-b911-75f9bbabe9ff	GERENTE_GENERAL	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
29	2026-06-12 16:26:26.814317-04	auditor	8288ec0e-3c6d-43ba-8bee-765a8419883e	AUDITOR	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
30	2026-06-12 16:27:04.674925-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
31	2026-06-12 16:27:38.061378-04	cajero_sur	8bb51c66-7b65-4b6e-8412-e548133f3e4a	CAJERO	2	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
32	2026-06-12 16:28:00.632724-04	cajero_elalto	9f5f2051-1a46-4431-99aa-c3b44ec53811	CAJERO	3	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
33	2026-06-12 16:28:20.609303-04	almacen_centro	9a733efa-12a0-4f43-a560-aebf811dc11a	ALMACENERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
34	2026-06-12 16:28:47.167669-04	ia_bot	19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	SISTEMA_IA	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
35	2026-06-12 16:29:37.980496-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Backend Test	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
36	2026-06-12 16:31:13.34817-04	cajero_sur	8bb51c66-7b65-4b6e-8412-e548133f3e4a	CAJERO	2	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
37	2026-06-12 16:48:03.546385-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
38	2026-06-12 18:52:52.076786-04	cajero_sur	8bb51c66-7b65-4b6e-8412-e548133f3e4a	CAJERO	2	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
39	2026-06-12 19:11:53.715041-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
40	2026-06-12 19:12:42.154824-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
41	2026-06-12 19:57:17.064097-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
42	2026-06-12 20:01:20.523386-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
43	2026-06-12 20:02:08.423585-04	cajero_sur	8bb51c66-7b65-4b6e-8412-e548133f3e4a	CAJERO	2	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
44	2026-06-12 20:03:19.935207-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
45	2026-06-12 20:03:22.616541-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
46	2026-06-12 21:13:13.212924-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Backend Test	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
47	2026-06-12 21:37:17.173862-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
48	2026-06-12 22:32:22.305219-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
49	2026-06-12 22:38:56.912385-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
50	2026-06-12 22:51:51.293096-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
51	2026-06-12 23:12:11.298565-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	70.00	ALTA	{"ip_bloqueada": false, "fuera_horario": true, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	EXIGIR_2FA_O_CAPTCHA
52	2026-06-12 23:12:22.078202-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	70.00	ALTA	{"ip_bloqueada": false, "fuera_horario": true, "fallos_ip_15min": 1, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 1}	EXIGIR_2FA_O_CAPTCHA
53	2026-06-12 23:12:40.676241-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	12.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 2, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
54	2026-06-12 23:16:02.155609-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	12.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 2, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
55	2026-06-12 23:22:06.840968-04	cajero_elalto	9f5f2051-1a46-4431-99aa-c3b44ec53811	CAJERO	3	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	70.00	ALTA	{"ip_bloqueada": false, "fuera_horario": true, "fallos_ip_15min": 2, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	EXIGIR_2FA_O_CAPTCHA
56	2026-06-12 23:22:15.81431-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	18.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 3, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
57	2026-06-12 23:25:37.559841-04	gerente	220bcdac-89f8-4e8b-b911-75f9bbabe9ff	GERENTE_GENERAL	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	70.00	ALTA	{"ip_bloqueada": false, "fuera_horario": true, "fallos_ip_15min": 3, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	EXIGIR_2FA_O_CAPTCHA
58	2026-06-12 23:26:06.237673-04	auditor	8288ec0e-3c6d-43ba-8bee-765a8419883e	AUDITOR	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	70.00	ALTA	{"ip_bloqueada": false, "fuera_horario": true, "fallos_ip_15min": 4, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	EXIGIR_2FA_O_CAPTCHA
59	2026-06-12 23:26:19.282617-04	almacen_centro	9a733efa-12a0-4f43-a560-aebf811dc11a	ALMACENERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	70.00	ALTA	{"ip_bloqueada": false, "fuera_horario": true, "fallos_ip_15min": 5, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	EXIGIR_2FA_O_CAPTCHA
60	2026-06-12 23:26:34.079059-04	ia_bot	19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	SISTEMA_IA	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	36.00	MEDIA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 6, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
61	2026-06-12 23:27:00.883263-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	36.00	MEDIA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 6, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
62	2026-06-12 23:37:42.186158-04	fddf	\N	\N	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	18.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 3, "ip_no_permitida": false, "dispositivo_nuevo": true, "fallos_usuario_15min": 0}	REGISTRAR
63	2026-06-12 23:42:06.268587-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	6.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 1, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
64	2026-06-12 23:50:45.911685-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	6.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 1, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
65	2026-06-12 23:58:22.261605-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
66	2026-06-13 09:28:31.067738-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
67	2026-06-13 09:44:17.895709-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
68	2026-06-13 10:10:06.03852-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
69	2026-06-13 11:54:59.77671-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Backend Test	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
70	2026-06-13 11:55:07.964894-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Backend Test	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
71	2026-06-13 14:50:46.418334-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
72	2026-06-13 15:02:44.95931-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
73	2026-06-13 15:03:27.018944-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
74	2026-06-13 15:51:36.028166-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
75	2026-06-13 15:53:27.911597-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
76	2026-06-13 15:54:16.824987-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
77	2026-06-13 15:56:23.411431-04	cajero_sur	8bb51c66-7b65-4b6e-8412-e548133f3e4a	CAJERO	2	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
78	2026-06-13 15:58:27.366254-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
79	2026-06-13 16:07:31.639383-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
80	2026-06-13 16:08:19.554553-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	40.00	MEDIA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	REGISTRAR
81	2026-06-13 16:08:35.908512-04	cajero_centro	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	16.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 1, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 1}	LOGIN_PERMITIDO
82	2026-06-13 16:10:36.539962-04	gerente	220bcdac-89f8-4e8b-b911-75f9bbabe9ff	GERENTE_GENERAL	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	6.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 1, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
83	2026-06-13 16:11:31.932936-04	auditor	8288ec0e-3c6d-43ba-8bee-765a8419883e	AUDITOR	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	70.00	ALTA	{"ip_bloqueada": false, "fuera_horario": true, "fallos_ip_15min": 1, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	EXIGIR_2FA_O_CAPTCHA
84	2026-06-13 16:11:43.967839-04	auditor	8288ec0e-3c6d-43ba-8bee-765a8419883e	AUDITOR	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	70.00	ALTA	{"ip_bloqueada": false, "fuera_horario": true, "fallos_ip_15min": 2, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 1}	EXIGIR_2FA_O_CAPTCHA
85	2026-06-13 16:12:14.838926-04	cajero_elalto	9f5f2051-1a46-4431-99aa-c3b44ec53811	CAJERO	3	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	18.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 3, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
86	2026-06-13 16:12:38.479319-04	almacen_centro	9a733efa-12a0-4f43-a560-aebf811dc11a	ALMACENERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	18.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 3, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
87	2026-06-13 16:13:04.862445-04	ia_bot	19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	SISTEMA_IA	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	18.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 3, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
88	2026-06-13 16:13:37.298252-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	18.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 3, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
89	2026-06-13 17:02:42.214008-04	admin	d59131e8-889f-4620-a173-69299bf7ce0e	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	0.00	BAJA	{"ip_bloqueada": false, "fuera_horario": false, "fallos_ip_15min": 0, "ip_no_permitida": false, "dispositivo_nuevo": false, "fallos_usuario_15min": 0}	LOGIN_PERMITIDO
\.


--
-- Data for Name: riesgos_venta; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.riesgos_venta (id_riesgo, fecha, id_venta, id_sucursal, id_cajero, riesgo, severidad, factores, recomendacion) FROM stdin;
\.


--
-- Data for Name: solicitudes_modelo_externo; Type: TABLE DATA; Schema: ai; Owner: postgres
--

COPY ai.solicitudes_modelo_externo (id_solicitud, id_modelo, fecha, entidad_tipo, entidad_id, payload, estado, observacion) FROM stdin;
\.


--
-- Data for Name: cajas; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.cajas (id_caja, id_sucursal, codigo, descripcion, activo) FROM stdin;
1	1	CEN-CAJA-01	Caja principal Centro	t
2	1	CEN-CAJA-02	Caja secundaria Centro	t
3	2	SUR-CAJA-01	Caja principal Zona Sur	t
4	2	SUR-CAJA-02	Caja secundaria Zona Sur	t
5	3	ALT-CAJA-01	Caja principal El Alto	t
6	3	ALT-CAJA-02	Caja secundaria El Alto	t
\.


--
-- Data for Name: categorias; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.categorias (id_categoria, nombre, descripcion, activo) FROM stdin;
1	Abarrotes	Productos básicos de consumo diario.	t
2	Lácteos	Leche, yogurt, queso y derivados.	t
3	Bebidas	Refrescos, aguas, jugos y bebidas no alcohólicas.	t
4	Limpieza	Artículos de limpieza del hogar.	t
5	Higiene Personal	Productos de aseo personal.	t
6	Carnes y Embutidos	Productos cárnicos y procesados.	t
7	Panadería	Pan, galletas y productos horneados.	t
\.


--
-- Data for Name: clientes; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.clientes (id_cliente, nombres, apellidos, ci_enc, email_enc, telefono_enc, id_sucursal_registro, creado_por, activo, created_at, updated_at) FROM stdin;
c4e9d394-ef5b-425c-b374-f093e6978fc2	Juan	Pérez Mamani	\\xc30d04090302ea8765a8b0809ebe75d23d01770116119e70ac551ac0440f7a8ad6036c2b86060ad1dd49144984c35748ccfe2c3c8335499a945df672547cbe88e2030348c4663168d769b98af7a5	\\xc30d040903024114287f41d6b2d565d24901752b7ca577ddd115085bb6253c396e24a50637f1ae37074b76393b66df47b9a8de558a9a2405fa6e17f33d20fbc09ae3d50db4e203b3d5e2dd24d4fff72c788b7559090b0cef10a5	\\xc30d0409030283becd1620e99b8463d23e01fa11a823d08eb9f9fb8899881f966c417df320952ceb6e01be3d67e434c4057f7bb66f1624b7fef952dd80daf3ef1aa46e3393a89851785a717c4b4695	1	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
5564f423-9f37-40b8-9a3e-23b666c1a35a	María	Quispe Flores	\\xc30d04090302e7711f1590af917377d23d01a9853ce676804064e0414842598f709b57a0c764c6f33ea9cdfcc6dda2404ba0ec11cacfc36683e793b9d2fb8a6677c8452d00de2e14892a49373ca8	\\xc30d04090302732298fb0ec264dc68d24b017702f50a0bf1fe8dbb35df74e00c13fd8d0d85a4f5712882e80bff6e58b25ef753eb6ac7d53175a3aa8949e48d9dc8ca59ff49429e59055add838baa6b90efb3a74aeea18181138a2966	\\xc30d04090302d3769095286ade8a69d23e01b31643fa6e96a41e7ece6e310feb27f58a2427054d560acf645f50e6ab2184dc01e7115f99bccfff1400d8789d9b146f2cb63153346dbfd1bcb3671315	2	8bb51c66-7b65-4b6e-8412-e548133f3e4a	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
6dc731f6-4a52-4e31-a938-a57f0862f872	Carlos	Choque Apaza	\\xc30d04090302d5af870ef57f40ec7cd23d01772a51701f96d6547f5b4265ccf0eb4d42d00f71792d5d384a0aca5d712c8e8393152e5fb60614985999aaf37253f391a79e7b910e3c96ed70725494	\\xc30d040903021b956be36eec6af363d24c014ca1108549b50737d84581634d60e9411d4b428804ad3713eed3783b1d8843abc8855f29e039b655ae648768a606b9e2e635be2d01c2d29e86268eaf29b8fcaca1e4a500f5bc86271b181e	\\xc30d040903023a7f0cb837ece95561d23e01ae2f3186d16276876c057f76d6c81cf5337c4f365ec6c77c37a87eddfc7a78b91fc9206011126fedfb1e1b093a1b5b0e474b46d9cf9c80d38b24e22320	3	9f5f2051-1a46-4431-99aa-c3b44ec53811	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: devoluciones; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.devoluciones (id_devolucion, id_venta, id_producto, cantidad, motivo, autorizado_por, fecha) FROM stdin;
\.


--
-- Data for Name: inventario; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.inventario (id_sucursal, id_producto, stock_actual, stock_minimo, stock_maximo, ubicacion, updated_at) FROM stdin;
3	1	70.00	15.00	120.00	Pasillo 2	2026-06-11 11:51:06.85233-04
3	2	70.00	15.00	120.00	Pasillo 3	2026-06-11 11:51:06.85233-04
2	3	65.00	15.00	120.00	Pasillo 4	2026-06-11 11:51:06.85233-04
3	3	70.00	15.00	120.00	Pasillo 4	2026-06-11 11:51:06.85233-04
2	4	65.00	15.00	120.00	Pasillo 5	2026-06-11 11:51:06.85233-04
3	4	70.00	15.00	120.00	Pasillo 5	2026-06-11 11:51:06.85233-04
2	5	65.00	15.00	120.00	Pasillo 6	2026-06-11 11:51:06.85233-04
3	5	70.00	15.00	120.00	Pasillo 6	2026-06-11 11:51:06.85233-04
3	11	69.00	15.00	120.00	Pasillo 5	2026-06-12 16:47:24.586596-04
2	6	65.00	15.00	120.00	Pasillo 7	2026-06-11 11:51:06.85233-04
3	6	70.00	15.00	120.00	Pasillo 7	2026-06-11 11:51:06.85233-04
3	12	69.00	15.00	120.00	Pasillo 6	2026-06-12 16:47:24.586596-04
2	7	65.00	15.00	120.00	Pasillo 1	2026-06-11 11:51:06.85233-04
3	7	70.00	15.00	120.00	Pasillo 1	2026-06-11 11:51:06.85233-04
1	8	80.00	15.00	120.00	Pasillo 2	2026-06-11 11:51:06.85233-04
2	8	65.00	15.00	120.00	Pasillo 2	2026-06-11 11:51:06.85233-04
3	8	70.00	15.00	120.00	Pasillo 2	2026-06-11 11:51:06.85233-04
2	13	64.00	15.00	120.00	Pasillo 7	2026-06-12 16:47:52.84021-04
2	9	65.00	15.00	120.00	Pasillo 3	2026-06-11 11:51:06.85233-04
3	9	70.00	15.00	120.00	Pasillo 3	2026-06-11 11:51:06.85233-04
2	10	65.00	15.00	120.00	Pasillo 4	2026-06-11 11:51:06.85233-04
3	10	70.00	15.00	120.00	Pasillo 4	2026-06-11 11:51:06.85233-04
1	13	80.00	15.00	120.00	Pasillo 7	2026-06-11 11:51:06.85233-04
3	13	70.00	15.00	120.00	Pasillo 7	2026-06-11 11:51:06.85233-04
3	14	70.00	15.00	120.00	Pasillo 1	2026-06-11 11:51:06.85233-04
3	15	70.00	15.00	120.00	Pasillo 2	2026-06-11 11:51:06.85233-04
2	16	65.00	15.00	120.00	Pasillo 3	2026-06-11 11:51:06.85233-04
3	16	70.00	15.00	120.00	Pasillo 3	2026-06-11 11:51:06.85233-04
2	17	65.00	15.00	120.00	Pasillo 4	2026-06-11 11:51:06.85233-04
3	17	70.00	15.00	120.00	Pasillo 4	2026-06-11 11:51:06.85233-04
2	18	65.00	15.00	120.00	Pasillo 5	2026-06-11 11:51:06.85233-04
2	19	65.00	15.00	120.00	Pasillo 6	2026-06-11 11:51:06.85233-04
2	12	63.00	15.00	120.00	Pasillo 6	2026-06-12 18:53:07.30177-04
2	20	65.00	15.00	120.00	Pasillo 7	2026-06-11 11:51:06.85233-04
3	20	70.00	15.00	120.00	Pasillo 7	2026-06-11 11:51:06.85233-04
2	11	63.00	15.00	120.00	Pasillo 5	2026-06-12 18:53:07.30177-04
2	15	63.00	15.00	120.00	Pasillo 2	2026-06-12 20:02:34.452827-04
2	14	63.00	15.00	120.00	Pasillo 1	2026-06-12 20:02:34.452827-04
1	1	75.00	15.00	120.00	Pasillo 2	2026-06-12 21:17:37.349456-04
1	5	77.00	15.00	120.00	Pasillo 6	2026-06-12 21:17:37.349456-04
1	6	68.00	15.00	120.00	Pasillo 7	2026-06-12 21:38:51.171469-04
1	10	76.00	15.00	120.00	Pasillo 4	2026-06-12 23:14:38.359105-04
1	16	70.00	15.00	120.00	Pasillo 3	2026-06-12 23:14:38.359105-04
1	20	79.00	15.00	120.00	Pasillo 7	2026-06-12 23:24:22.002705-04
1	3	79.00	15.00	120.00	Pasillo 4	2026-06-12 23:24:22.002705-04
1	17	77.00	15.00	120.00	Pasillo 4	2026-06-12 23:24:22.002705-04
1	7	79.00	15.00	120.00	Pasillo 1	2026-06-12 00:30:31.148449-04
1	18	76.00	15.00	120.00	Pasillo 5	2026-06-13 15:52:56.530564-04
1	15	78.00	15.00	120.00	Pasillo 2	2026-06-12 00:31:21.260166-04
1	14	77.00	15.00	120.00	Pasillo 1	2026-06-12 00:31:21.260166-04
1	2	73.00	15.00	120.00	Pasillo 3	2026-06-12 09:08:01.246131-04
1	9	76.00	15.00	120.00	Pasillo 3	2026-06-12 09:08:01.246131-04
1	4	79.00	15.00	120.00	Pasillo 5	2026-06-12 09:26:02.504229-04
1	19	66.00	15.00	120.00	Pasillo 6	2026-06-13 16:07:58.268597-04
1	11	60.00	15.00	120.00	Pasillo 5	2026-06-13 16:09:05.1159-04
1	12	54.00	15.00	120.00	Pasillo 6	2026-06-13 16:09:05.1159-04
2	1	64.00	15.00	120.00	Pasillo 2	2026-06-12 12:00:49.270609-04
2	2	64.00	15.00	120.00	Pasillo 3	2026-06-12 12:00:49.270609-04
3	19	68.00	15.00	120.00	Pasillo 6	2026-06-12 12:01:11.121774-04
3	18	69.00	15.00	120.00	Pasillo 5	2026-06-12 12:01:11.121774-04
\.


--
-- Data for Name: movimientos_inventario; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.movimientos_inventario (id_movimiento, id_sucursal, id_producto, tipo, cantidad, stock_anterior, stock_nuevo, referencia, descripcion, realizado_por, fecha) FROM stdin;
1	1	1	VENTA	2.00	80.00	78.00	199ffb50-5ed2-477e-87b3-602d3bb2685a	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-11 22:24:54.027174-04
2	1	5	VENTA	1.00	80.00	79.00	199ffb50-5ed2-477e-87b3-602d3bb2685a	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-11 22:24:54.027174-04
3	1	2	VENTA	1.00	80.00	79.00	38c4d97c-7b44-4109-8f55-0d3760d8c989	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-11 22:27:47.434873-04
4	1	6	VENTA	1.00	80.00	79.00	38c4d97c-7b44-4109-8f55-0d3760d8c989	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-11 22:27:47.434873-04
5	1	16	VENTA	3.00	80.00	77.00	0c18bf8e-324c-4596-afc8-92dc450cbd44	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:15:04.478586-04
6	1	2	VENTA	2.00	79.00	77.00	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:15:23.356919-04
7	1	16	VENTA	1.00	77.00	76.00	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:15:23.356919-04
8	1	9	VENTA	1.00	80.00	79.00	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:15:23.356919-04
9	1	10	VENTA	1.00	80.00	79.00	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:15:23.356919-04
10	1	12	VENTA	1.00	80.00	79.00	277991f7-2ca7-43e7-856f-a411f5d45d0e	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:17:16.78786-04
11	1	14	VENTA	1.00	80.00	79.00	277991f7-2ca7-43e7-856f-a411f5d45d0e	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:17:16.78786-04
12	1	11	VENTA	1.00	80.00	79.00	277991f7-2ca7-43e7-856f-a411f5d45d0e	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:17:16.78786-04
13	1	6	VENTA	1.00	79.00	78.00	277991f7-2ca7-43e7-856f-a411f5d45d0e	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:17:16.78786-04
14	1	10	VENTA	1.00	79.00	78.00	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:20:39.015181-04
15	1	9	VENTA	1.00	79.00	78.00	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:20:39.015181-04
16	1	16	VENTA	1.00	76.00	75.00	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:20:39.015181-04
17	1	17	VENTA	1.00	80.00	79.00	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:20:39.015181-04
18	1	12	VENTA	1.00	79.00	78.00	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:20:39.015181-04
19	1	11	VENTA	1.00	79.00	78.00	090ae236-2aa4-45e8-9212-388cfc782aee	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:26:06.580766-04
20	1	12	VENTA	1.00	78.00	77.00	090ae236-2aa4-45e8-9212-388cfc782aee	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:26:06.580766-04
21	1	19	VENTA	1.00	80.00	79.00	090ae236-2aa4-45e8-9212-388cfc782aee	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:26:06.580766-04
22	1	18	VENTA	1.00	80.00	79.00	090ae236-2aa4-45e8-9212-388cfc782aee	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:26:06.580766-04
23	1	14	VENTA	1.00	79.00	78.00	dc0b8cbf-2727-4975-a001-f4010a889f68	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:26:14.147878-04
24	1	15	VENTA	1.00	80.00	79.00	dc0b8cbf-2727-4975-a001-f4010a889f68	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:26:14.147878-04
25	1	1	VENTA	1.00	78.00	77.00	dc0b8cbf-2727-4975-a001-f4010a889f68	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:26:14.147878-04
26	1	2	VENTA	1.00	77.00	76.00	dc0b8cbf-2727-4975-a001-f4010a889f68	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:26:14.147878-04
27	1	9	VENTA	1.00	78.00	77.00	8b4e043f-50b1-415d-8e7f-a4b31858fffc	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:30:31.148449-04
28	1	16	VENTA	1.00	75.00	74.00	8b4e043f-50b1-415d-8e7f-a4b31858fffc	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:30:31.148449-04
29	1	17	VENTA	1.00	79.00	78.00	8b4e043f-50b1-415d-8e7f-a4b31858fffc	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:30:31.148449-04
30	1	5	VENTA	1.00	79.00	78.00	8b4e043f-50b1-415d-8e7f-a4b31858fffc	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:30:31.148449-04
31	1	7	VENTA	1.00	80.00	79.00	8b4e043f-50b1-415d-8e7f-a4b31858fffc	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:30:31.148449-04
32	1	16	VENTA	3.00	74.00	71.00	be798220-758b-43c5-9546-5149d40275a7	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:31:02.251429-04
33	1	19	VENTA	1.00	79.00	78.00	be798220-758b-43c5-9546-5149d40275a7	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:31:02.251429-04
34	1	12	VENTA	4.00	77.00	73.00	be798220-758b-43c5-9546-5149d40275a7	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:31:02.251429-04
35	1	15	VENTA	1.00	79.00	78.00	1c5ea7d4-ee25-4163-af2c-de5d8f59bb46	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:31:21.260166-04
36	1	14	VENTA	1.00	78.00	77.00	1c5ea7d4-ee25-4163-af2c-de5d8f59bb46	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:31:21.260166-04
37	1	19	VENTA	1.00	78.00	77.00	255420f2-cdaf-4583-a92f-425d324c4d56	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 08:41:48.046703-04
38	1	12	VENTA	1.00	73.00	72.00	255420f2-cdaf-4583-a92f-425d324c4d56	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 08:41:48.046703-04
39	1	11	VENTA	1.00	78.00	77.00	255420f2-cdaf-4583-a92f-425d324c4d56	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 08:41:48.046703-04
40	1	6	VENTA	1.00	78.00	77.00	255420f2-cdaf-4583-a92f-425d324c4d56	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 08:41:48.046703-04
41	1	2	VENTA	3.00	76.00	73.00	c8e19133-2280-4d00-9aa9-6f117b2ed085	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 09:08:01.246131-04
42	1	10	VENTA	1.00	78.00	77.00	c8e19133-2280-4d00-9aa9-6f117b2ed085	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 09:08:01.246131-04
43	1	9	VENTA	1.00	77.00	76.00	c8e19133-2280-4d00-9aa9-6f117b2ed085	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 09:08:01.246131-04
44	1	4	VENTA	1.00	80.00	79.00	9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 09:26:02.504229-04
45	1	11	VENTA	1.00	77.00	76.00	0088d017-91ff-4582-adb3-a470da717a24	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 11:52:01.454654-04
46	1	6	VENTA	1.00	77.00	76.00	0088d017-91ff-4582-adb3-a470da717a24	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 11:52:01.454654-04
47	1	6	VENTA	1.00	76.00	75.00	a06a61bf-2f77-40eb-85b3-892a65c45274	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 11:52:12.044463-04
48	1	12	VENTA	1.00	72.00	71.00	a06a61bf-2f77-40eb-85b3-892a65c45274	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 11:52:12.044463-04
49	1	19	VENTA	1.00	77.00	76.00	a06a61bf-2f77-40eb-85b3-892a65c45274	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 11:52:12.044463-04
50	2	1	VENTA	1.00	65.00	64.00	be6144ad-0ffe-41e5-9996-55d2917b2f9d	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 12:00:49.270609-04
51	2	2	VENTA	1.00	65.00	64.00	be6144ad-0ffe-41e5-9996-55d2917b2f9d	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 12:00:49.270609-04
52	3	19	VENTA	2.00	70.00	68.00	acb21b3d-9a71-4c15-9951-86b3a17a79fb	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 12:01:11.121774-04
53	3	18	VENTA	1.00	70.00	69.00	acb21b3d-9a71-4c15-9951-86b3a17a79fb	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 12:01:11.121774-04
54	1	11	VENTA	1.00	76.00	75.00	fc2936a6-570a-4f7d-82ef-74c3ece132eb	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 12:09:21.873524-04
55	1	12	VENTA	1.00	71.00	70.00	fc2936a6-570a-4f7d-82ef-74c3ece132eb	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 12:09:21.873524-04
56	1	12	VENTA	1.00	70.00	69.00	958a1ed8-8938-4d24-9dc2-9c65a69454f1	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 13:34:54.670455-04
57	1	12	VENTA	1.00	69.00	68.00	b1d200ea-36b5-424a-ae73-7df8e0e19743	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:03:30.795702-04
58	1	11	VENTA	1.00	75.00	74.00	b1d200ea-36b5-424a-ae73-7df8e0e19743	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:03:30.795702-04
59	1	19	VENTA	1.00	76.00	75.00	a2422e01-25dc-40a0-946c-d89073819d60	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:44:01.375199-04
60	1	12	VENTA	1.00	68.00	67.00	a2422e01-25dc-40a0-946c-d89073819d60	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:44:01.375199-04
61	1	11	VENTA	1.00	74.00	73.00	be6bdaa7-9cbc-4daa-97e7-a10cc60876e7	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:48:40.146174-04
62	1	12	VENTA	1.00	67.00	66.00	be6bdaa7-9cbc-4daa-97e7-a10cc60876e7	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:48:40.146174-04
63	1	12	VENTA	1.00	66.00	65.00	046f8ab4-4297-4e05-9fec-de2f18c6c350	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:59:05.722915-04
64	1	19	VENTA	1.00	75.00	74.00	046f8ab4-4297-4e05-9fec-de2f18c6c350	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:59:05.722915-04
65	1	6	VENTA	3.00	75.00	72.00	73eceae4-826e-45f6-b989-ab2c7684686e	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 15:10:31.963028-04
66	1	11	VENTA	2.00	73.00	71.00	73eceae4-826e-45f6-b989-ab2c7684686e	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 15:10:31.963028-04
67	1	12	VENTA	1.00	65.00	64.00	faf57763-4fc6-4fbc-9f3a-d3827b24f8c6	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 15:23:01.325518-04
68	1	19	VENTA	1.00	74.00	73.00	faf57763-4fc6-4fbc-9f3a-d3827b24f8c6	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 15:23:01.325518-04
69	2	12	VENTA	1.00	65.00	64.00	2157eb2c-6d30-4f6d-9214-390eab355514	Salida automática por venta	8bb51c66-7b65-4b6e-8412-e548133f3e4a	2026-06-12 16:46:36.469308-04
70	2	11	VENTA	1.00	65.00	64.00	2157eb2c-6d30-4f6d-9214-390eab355514	Salida automática por venta	8bb51c66-7b65-4b6e-8412-e548133f3e4a	2026-06-12 16:46:36.469308-04
71	3	11	VENTA	1.00	70.00	69.00	552a596d-d877-4513-9ce7-1bf2fd9e3893	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 16:47:24.586596-04
72	3	12	VENTA	1.00	70.00	69.00	552a596d-d877-4513-9ce7-1bf2fd9e3893	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 16:47:24.586596-04
73	2	13	VENTA	1.00	65.00	64.00	19eb765d-3107-4aa5-a85d-3f9c90b12f20	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 16:47:52.84021-04
74	2	15	VENTA	1.00	65.00	64.00	19eb765d-3107-4aa5-a85d-3f9c90b12f20	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 16:47:52.84021-04
75	2	14	VENTA	1.00	65.00	64.00	19eb765d-3107-4aa5-a85d-3f9c90b12f20	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 16:47:52.84021-04
76	1	11	VENTA	1.00	71.00	70.00	84a603df-4f01-4ff8-9d3d-f524bf2cb3b6	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 16:48:25.214126-04
77	1	6	VENTA	1.00	72.00	71.00	84a603df-4f01-4ff8-9d3d-f524bf2cb3b6	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 16:48:25.214126-04
78	1	12	VENTA	1.00	64.00	63.00	feafab27-2208-40af-8bad-8a013c52103a	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 17:11:32.623092-04
79	1	19	VENTA	1.00	73.00	72.00	feafab27-2208-40af-8bad-8a013c52103a	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 17:11:32.623092-04
80	1	6	VENTA	1.00	71.00	70.00	6d0099f1-530b-4374-bf0f-126d1028b79c	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 17:12:45.461839-04
81	1	11	VENTA	1.00	70.00	69.00	6d0099f1-530b-4374-bf0f-126d1028b79c	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 17:12:45.461839-04
82	1	11	VENTA	1.00	69.00	68.00	b1486b17-2d50-4cfe-82be-e3812870c394	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 18:48:01.549003-04
83	1	12	VENTA	1.00	63.00	62.00	b1486b17-2d50-4cfe-82be-e3812870c394	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 18:48:01.549003-04
84	2	12	VENTA	1.00	64.00	63.00	8113cbfa-009d-4ff3-88fa-e95f712bedf5	Salida automática por venta	8bb51c66-7b65-4b6e-8412-e548133f3e4a	2026-06-12 18:53:07.30177-04
85	2	11	VENTA	1.00	64.00	63.00	8113cbfa-009d-4ff3-88fa-e95f712bedf5	Salida automática por venta	8bb51c66-7b65-4b6e-8412-e548133f3e4a	2026-06-12 18:53:07.30177-04
86	1	11	VENTA	1.00	68.00	67.00	a49fdb1b-fbe9-4ee1-ab17-15a337a356b2	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 19:14:33.798319-04
87	1	6	VENTA	1.00	70.00	69.00	a49fdb1b-fbe9-4ee1-ab17-15a337a356b2	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 19:14:33.798319-04
88	2	15	VENTA	1.00	64.00	63.00	d1777694-f063-4de4-ad2d-fa6885ed9afa	Salida automática por venta	8bb51c66-7b65-4b6e-8412-e548133f3e4a	2026-06-12 20:02:34.452827-04
89	2	14	VENTA	1.00	64.00	63.00	d1777694-f063-4de4-ad2d-fa6885ed9afa	Salida automática por venta	8bb51c66-7b65-4b6e-8412-e548133f3e4a	2026-06-12 20:02:34.452827-04
90	1	11	VENTA	1.00	67.00	66.00	1a0f1b5e-ac77-4887-9c89-7a78fdaca603	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 20:03:51.345475-04
91	1	12	VENTA	1.00	62.00	61.00	1a0f1b5e-ac77-4887-9c89-7a78fdaca603	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 20:03:51.345475-04
92	1	1	VENTA	2.00	77.00	75.00	1c24c00b-6c64-4706-bfb0-3bfd54671178	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 21:17:37.349456-04
93	1	5	VENTA	1.00	78.00	77.00	1c24c00b-6c64-4706-bfb0-3bfd54671178	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 21:17:37.349456-04
94	1	6	VENTA	1.00	69.00	68.00	dd4828e3-ce9d-47ce-af60-e05b9f9465ed	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 21:38:51.171469-04
95	1	11	VENTA	1.00	66.00	65.00	dd4828e3-ce9d-47ce-af60-e05b9f9465ed	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 21:38:51.171469-04
96	1	10	VENTA	1.00	77.00	76.00	56932c98-e4c8-4aed-98c5-bd583d7a038c	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:14:38.359105-04
97	1	16	VENTA	1.00	71.00	70.00	56932c98-e4c8-4aed-98c5-bd583d7a038c	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:14:38.359105-04
98	1	11	VENTA	1.00	65.00	64.00	d49d8c29-7795-41d3-98a4-45241f33fb8a	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:17:45.042809-04
99	1	12	VENTA	1.00	61.00	60.00	d49d8c29-7795-41d3-98a4-45241f33fb8a	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:17:45.042809-04
100	1	19	VENTA	2.00	72.00	70.00	d49d8c29-7795-41d3-98a4-45241f33fb8a	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:17:45.042809-04
101	1	18	VENTA	1.00	79.00	78.00	d49d8c29-7795-41d3-98a4-45241f33fb8a	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:17:45.042809-04
102	1	12	VENTA	1.00	60.00	59.00	d3d6f4e6-1902-44c3-b708-835e8a702b51	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:23:14.248966-04
103	1	18	VENTA	1.00	78.00	77.00	d3d6f4e6-1902-44c3-b708-835e8a702b51	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:23:14.248966-04
104	1	19	VENTA	1.00	70.00	69.00	d3d6f4e6-1902-44c3-b708-835e8a702b51	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:23:14.248966-04
105	1	20	VENTA	1.00	80.00	79.00	800651ca-35da-47ca-8c3a-9440a5d16d86	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:24:22.002705-04
106	1	3	VENTA	1.00	80.00	79.00	800651ca-35da-47ca-8c3a-9440a5d16d86	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:24:22.002705-04
107	1	17	VENTA	1.00	78.00	77.00	800651ca-35da-47ca-8c3a-9440a5d16d86	Salida automática por venta	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:24:22.002705-04
108	1	12	VENTA	1.00	59.00	58.00	52ba9653-6aa9-463c-aac0-a43dc059cb66	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:52:26.770863-04
109	1	11	VENTA	1.00	64.00	63.00	52ba9653-6aa9-463c-aac0-a43dc059cb66	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:52:26.770863-04
110	1	19	VENTA	1.00	69.00	68.00	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:52:56.530564-04
111	1	12	VENTA	1.00	58.00	57.00	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:52:56.530564-04
112	1	18	VENTA	1.00	77.00	76.00	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:52:56.530564-04
113	1	11	VENTA	1.00	63.00	62.00	7e39dde2-4809-4992-857c-03d9b3e91043	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:59:03.589662-04
114	1	12	VENTA	1.00	57.00	56.00	7e39dde2-4809-4992-857c-03d9b3e91043	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:59:03.589662-04
115	1	19	VENTA	1.00	68.00	67.00	7e39dde2-4809-4992-857c-03d9b3e91043	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:59:03.589662-04
116	1	11	VENTA	1.00	62.00	61.00	759f4f61-080d-443b-aa82-995590bfc1d9	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 16:07:58.268597-04
117	1	12	VENTA	1.00	56.00	55.00	759f4f61-080d-443b-aa82-995590bfc1d9	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 16:07:58.268597-04
118	1	19	VENTA	1.00	67.00	66.00	759f4f61-080d-443b-aa82-995590bfc1d9	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 16:07:58.268597-04
119	1	11	VENTA	1.00	61.00	60.00	a3cfbfa6-177c-410e-98d6-a3b318e514d0	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 16:09:05.1159-04
120	1	12	VENTA	1.00	55.00	54.00	a3cfbfa6-177c-410e-98d6-a3b318e514d0	Salida automática por venta	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 16:09:05.1159-04
\.


--
-- Data for Name: pedidos_virtuales; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.pedidos_virtuales (id_pedido, codigo, cliente, telefono_ci, sucursal, estado, total_estimado, items, fecha_creacion, fecha_confirmacion, id_venta, observacion) FROM stdin;
23095c45-3ba9-438d-82d4-cac18344ea78	PED-20260612-9866	Cliente Demo	76543210	Supermarket Centro	CONFIRMADO	24.00	[{"cantidad": 2, "producto": "Arroz Grano de Oro 1kg", "subtotal": 17.00, "id_producto": 1, "precio_venta": 8.50}, {"cantidad": 1, "producto": "Leche Entera 1L", "subtotal": 7.00, "id_producto": 5, "precio_venta": 7.00}]	2026-06-12 21:08:34.489547-04	2026-06-12 21:17:37.462995-04	1c24c00b-6c64-4706-bfb0-3bfd54671178	Pedido confirmado por cajero y convertido en venta real.
95d081cf-77d2-45bf-8066-1b91288a3de6	PED-20260612-8170	pablo escobar	68744612	Supermarket Centro	CONFIRMADO	26.00	[{"cantidad": 1, "producto": "Yogurt Frutilla 1L", "subtotal": 10.00, "id_producto": 6, "precio_venta": 10.00}, {"cantidad": 1, "producto": "Detergente 1kg", "subtotal": 16.00, "id_producto": 11, "precio_venta": 16.00}]	2026-06-12 21:36:03.290625-04	2026-06-12 21:38:51.270506-04	dd4828e3-ce9d-47ce-af60-e05b9f9465ed	Pedido confirmado por cajero y convertido en venta real.
9a6ef166-2f75-4ac8-b29b-5c7b369adced	PED-20260612-2152	juan perez	4456421	Supermarket Centro	CONFIRMADO	25.50	[{"cantidad": 1, "producto": "Jugo Durazno 1L", "subtotal": 8.00, "id_producto": 10, "precio_venta": 8.00}, {"cantidad": 1, "producto": "Pollo por kg", "subtotal": 17.50, "id_producto": 16, "precio_venta": 17.50}]	2026-06-12 23:10:51.475691-04	2026-06-12 23:14:38.459853-04	56932c98-e4c8-4aed-98c5-bd583d7a038c	Pedido confirmado por cajero y convertido en venta real.
ae7b71d1-4f1f-43d5-8c33-6ced6c9df1ac	PED-20260612-8268	alan brito	78961231	Supermarket El Alto	CONFIRMADO	12.20	[{"cantidad": 1, "producto": "Lavandina 1L", "subtotal": 6.50, "id_producto": 12, "precio_venta": 6.50}, {"cantidad": 1, "producto": "Pan Marraqueta", "subtotal": 0.70, "id_producto": 18, "precio_venta": 0.70}, {"cantidad": 1, "producto": "Galletas Vainilla", "subtotal": 5.00, "id_producto": 19, "precio_venta": 5.00}]	2026-06-12 23:21:15.592658-04	2026-06-12 23:23:14.36765-04	d3d6f4e6-1902-44c3-b708-835e8a702b51	Pedido confirmado por cajero y convertido en venta real.
20dbf1b3-fd91-43c5-a521-3174110babee	PED-20260613-2433	demo	123456	Supermarket Centro	PENDIENTE	22.50	[{"cantidad": 1, "producto": "Detergente 1kg", "subtotal": 16.00, "id_producto": 11, "precio_venta": 16.00}, {"cantidad": 1, "producto": "Lavandina 1L", "subtotal": 6.50, "id_producto": 12, "precio_venta": 6.50}]	2026-06-13 15:57:37.196626-04	\N	\N	Pedido virtual generado desde tienda pública.
a00a86fb-6b14-4d4c-a12a-2a810470b57a	PED-20260613-7454	demo2	1234567	Supermarket Centro	PENDIENTE	22.50	[{"cantidad": 1, "producto": "Detergente 1kg", "subtotal": 16.00, "id_producto": 11, "precio_venta": 16.00}, {"cantidad": 1, "producto": "Lavandina 1L", "subtotal": 6.50, "id_producto": 12, "precio_venta": 6.50}]	2026-06-13 16:01:49.573869-04	\N	\N	Pedido virtual generado desde tienda pública.
00d7166a-7d07-4752-8c8f-8bac82445602	PED-20260613-3073	demo4	163343	Supermarket Centro	CONFIRMADO	27.50	[{"cantidad": 1, "producto": "Detergente 1kg", "subtotal": 16.00, "id_producto": 11, "precio_venta": 16.00}, {"cantidad": 1, "producto": "Lavandina 1L", "subtotal": 6.50, "id_producto": 12, "precio_venta": 6.50}, {"cantidad": 1, "producto": "Galletas Vainilla", "subtotal": 5.00, "id_producto": 19, "precio_venta": 5.00}]	2026-06-13 16:06:49.883201-04	2026-06-13 16:07:58.369783-04	759f4f61-080d-443b-aa82-995590bfc1d9	Pedido confirmado por cajero y convertido en venta real.
a1e1abd1-be7a-48b2-9a16-2d192dbcb9b6	PED-20260613-1950	demo3	1234569	Supermarket Centro	CONFIRMADO	22.50	[{"cantidad": 1, "producto": "Detergente 1kg", "subtotal": 16.00, "id_producto": 11, "precio_venta": 16.00}, {"cantidad": 1, "producto": "Lavandina 1L", "subtotal": 6.50, "id_producto": 12, "precio_venta": 6.50}]	2026-06-13 16:06:07.171763-04	2026-06-13 16:09:05.208737-04	a3cfbfa6-177c-410e-98d6-a3b318e514d0	Pedido confirmado por cajero y convertido en venta real.
\.


--
-- Data for Name: productos; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.productos (id_producto, codigo_barra, nombre, descripcion, id_categoria, id_proveedor, precio_compra, precio_venta, unidad_medida, activo, created_at, updated_at) FROM stdin;
1	775000000001	Arroz Grano de Oro 1kg	Arroz seleccionado bolsa 1kg	1	1	6.50	8.50	bolsa	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
2	775000000002	Azúcar Blanca 1kg	Azúcar blanca refinada	1	1	5.80	7.50	bolsa	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
3	775000000003	Fideo Cortado 400g	Fideo familiar paquete 400g	1	1	3.20	4.80	paquete	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
4	775000000004	Aceite Vegetal 900ml	Aceite vegetal botella 900ml	1	1	9.00	12.50	botella	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
5	775000000005	Leche Entera 1L	Leche entera larga vida	2	2	5.00	7.00	unidad	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
6	775000000006	Yogurt Frutilla 1L	Yogurt sabor frutilla	2	2	7.50	10.00	unidad	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
7	775000000007	Queso Fresco 500g	Queso fresco tradicional	2	2	18.00	24.00	unidad	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
8	775000000008	Agua Mineral 2L	Agua mineral sin gas	3	3	3.00	5.00	botella	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
9	775000000009	Refresco Cola 2L	Bebida gaseosa cola	3	3	7.00	10.50	botella	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
10	775000000010	Jugo Durazno 1L	Jugo sabor durazno	3	3	5.50	8.00	unidad	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
11	775000000011	Detergente 1kg	Detergente en polvo	4	4	11.00	16.00	bolsa	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
12	775000000012	Lavandina 1L	Lavandina desinfectante	4	4	4.00	6.50	botella	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
13	775000000013	Jabón Tocador	Jabón de tocador familiar	5	4	2.50	4.00	unidad	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
14	775000000014	Shampoo 400ml	Shampoo familiar	5	4	13.00	20.00	botella	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
15	775000000015	Papel Higiénico x4	Pack papel higiénico 4 unidades	5	4	12.00	18.00	pack	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
16	775000000016	Pollo por kg	Pollo fresco por kilogramo	6	1	13.00	17.50	kg	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
17	775000000017	Salchicha 500g	Salchicha familiar	6	1	12.00	18.00	paquete	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
18	775000000018	Pan Marraqueta	Pan marraqueta por unidad	7	1	0.35	0.70	unidad	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
19	775000000019	Galletas Vainilla	Galletas dulces sabor vainilla	7	1	3.00	5.00	paquete	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
20	775000000020	Café Instantáneo 170g	Café instantáneo frasco 170g	1	1	21.00	30.00	frasco	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: proveedores; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.proveedores (id_proveedor, razon_social, nit, contacto, email_enc, telefono_enc, direccion, activo, created_at, updated_at) FROM stdin;
1	Distribuidora Andina S.R.L.	1020304050	Carlos Mamani	\\xc30d04090302d9ec4e9bed93ad1272d24601e373675ad839a194a362ba105c1a35931ce3f2b67046e07b65ec9077ac1f390e29236fc2455988de3e89a748cf49f771b4a1f7d0bb465997fca46ff05d68b2fca092e96f5f	\\xc30d0409030261d8bc7e1238fe8a7dd23b01e09e5c600399109908db0a19721b7f98c5efe5444968bfc4a489e9cc35316169fb505671331f992f971d9ab106b3c9a120ba04d2bf4e1ae798db	La Paz - Bolivia	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
2	Lácteos del Valle S.A.	2030405060	María Quispe	\\xc30d0409030201c5c43e1599193076d24d01a0693b6cf6ee6c2de9c2c08466e9b266c7270e89ff3830081000c4ee65fffc3e411017b2dba845af704aa2939a2b70f422f3f4841f4e63650aeea3a919e170c9a9ee6b70735a7b205f34169a	\\xc30d040903022fbffc74ad82fb0e7bd23b012e30b69c9711319ddbe3e656ad353b745771a4a98586ac4ac53cd1e1e166b0a3569cd1ea49c5752edac4d609fa8a2bb74df69afcfb629efdc02e	Achocalla - La Paz	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
3	Bebidas Altiplano S.A.	3040506070	Rodrigo Flores	\\xc30d04090302886145d409e15ff476d24c01ed58b5f4cc8945ec73295d7f7698dad05d196afd952ca907b028c903dfdc2c7fc368f8f349080fc2627c8309756caab21a53e4168fe7c4d30c607732d797421b2445468f90c60485eb9c7c	\\xc30d040903027b1175d93c79637462d23b01616b62f137bf01e8a9fa6c8bb5304b18ad94353951f7d50ca17a05226d06b5f5c60009145653167c1181c3915e7bef3c9d954ac2095261f84b0a	El Alto - Bolivia	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
4	Limpieza Total S.R.L.	4050607080	Ana Choque	\\xc30d04090302def4ad3593a5626362d25201381fe69de5336de3e25c5898fd167a8c87352eb1f9ef0bac1eaa1ebc746f31200d60d4c9b3b0dd4c3e0e0a5aaad5231a2e47057239274b4fcb98a4c86cb84942b5c11c001b2f8003da71c15707e75ab846	\\xc30d04090302650c347ff445d1056ed23b0169dae1a1b898b3986a50ad83a6a75c98d51b67f5f0e1e5505cfeeadc1898dfe85864c80b6bbd5babaacbdd980b09733fd30b55c57821f42823e1	La Paz - Bolivia	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: roles; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.roles (id_rol, nombre, descripcion, nivel_seguridad, activo) FROM stdin;
1	ADMIN	Control total del sistema y configuración de seguridad.	10	t
2	GERENTE_GENERAL	Acceso gerencial a todas las sucursales y reportes.	9	t
3	AUDITOR	Acceso de lectura a auditoría, eventos y reportes de seguridad.	8	t
4	CAJERO	Registro de ventas y clientes dentro de su sucursal.	4	t
5	ALMACENERO	Gestión de inventario dentro de su sucursal.	5	t
6	SISTEMA_IA	Usuario técnico para procesos automáticos de IA y análisis.	7	t
\.


--
-- Data for Name: sucursales; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.sucursales (id_sucursal, nombre, ciudad, zona, direccion, telefono, activo, created_at, updated_at) FROM stdin;
1	Supermarket Centro	La Paz	Centro	Av. Camacho, zona central de La Paz	22110001	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
2	Supermarket Zona Sur	La Paz	Zona Sur	Av. Ballivián, sector comercial Zona Sur	22770002	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
3	Supermarket El Alto	El Alto	Ceja	Av. 6 de Marzo, zona comercial El Alto	22880003	t	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: usuarios; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.usuarios (id_usuario, username, password_hash, nombre_completo, email_enc, telefono_enc, id_rol, id_sucursal, activo, intentos_fallidos, bloqueado_hasta, last_login_at, created_at, updated_at, password_cambiado_en, requiere_cambio_password) FROM stdin;
d59131e8-889f-4620-a173-69299bf7ce0e	admin	$2a$12$4SUB5veHwHnagbLgWbYjLua/uHM9PBPVXutBkFFiHN7ZQ6bD/LobW	Administrador General Supermarket	\\xc30d04090302c1ee5635f12bb3e46ed24a016fa9eb3585f5a435d9ad951dc58dcb73462a3a464366094536ebd4ecb312822439eb46223398319cff204442fc6dc95ffc68e9d2ad60f0088bb24b274aa51e253734e4448c0135198d	\\xc30d040903026ea02ab7a295bccf66d23a01fd77e93789521bbb3c854038fd0e0ac89e7d94c8e3c82752617e14e68d10a3394af049b4a9b300882306249001ffa5f424d680ae00ee3f9d82	1	\N	t	0	\N	2026-06-13 17:02:42.214008-04	2026-06-11 11:51:06.85233-04	2026-06-13 17:02:42.214008-04	2026-06-11 11:51:06.85233-04	f
8bb51c66-7b65-4b6e-8412-e548133f3e4a	cajero_sur	$2a$12$BHG3JLXFy1v8xMqEDiK6W.yIw..SMBzcRLaeVgapEgFex0Y2U9Vp.	Cajero Sucursal Zona Sur	\\xc30d040903027aa32dc4924c8cd06dd24f01abf3f06416d4824997469dd1cbb05eb8cf69daeae1a8283d8dba3d87a100579c5916142e9c16545de658b903794ec75c178460f4dc2800a5b7144348b681dfa0a4cd5db548937ddb10ba1dd2c74c	\\xc30d040903022908303c29d729c57ed23a01d51f3bbf1aecc8ab7efad7d549deef5c9066a6c16a98c04bf2bab7bf8ab8ce828b47b0831a385736f74c169bfe1747d0875241eb6f62e74f53	4	2	t	0	\N	2026-06-13 15:56:23.411431-04	2026-06-11 11:51:06.85233-04	2026-06-13 15:56:23.411431-04	2026-06-11 11:51:06.85233-04	f
8288ec0e-3c6d-43ba-8bee-765a8419883e	auditor	$2a$12$1qy2GW/FkhOSN8Pt4qAOJOUndXFsyN8wQOrn08Gs/9bC4E1W2KLoC	Auditor de Seguridad Supermarket	\\xc30d04090302cb2730865ecdf0bf7bd24e01a42c71c8004e3507c552a84af7ab60c55d6fc6525864ac93e80f80d2e9dad2b133bf781f9a62da95523b837cc92837c2b73998a1b40a43dc535b97212fbf803d7275f411fe1f7ea49fe27c00c0	\\xc30d0409030212e0135ae78eef0677d23a01a5184e2635c64481289a5591130185d3e4b8d8cc7d9d3a50a35ac01869e51e3739d9ebd2d377ec1d102c3710ddf2f885e35d44584d10965df9	3	\N	t	0	\N	2026-06-12 16:26:26.814317-04	2026-06-11 11:51:06.85233-04	2026-06-12 16:26:26.814317-04	2026-06-11 11:51:06.85233-04	f
e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	$2a$12$xseD175r48xCQz4pYTwZBeo4QMhY3LUU9rov10NDra.zvpcr1XW4a	Cajero Sucursal Centro	\\xc30d04090302ebb31c3a6c09ac1a70d25201f3753318d60e7e382d8c7201dfd263728232888196e25a9c4a82dc49ff7f90d99c37b1959bbdf3c9594e93c99a1483466b0eb77f0ce5336f927c9f1e6894814ea6046c8d739bb016a3ebe86c5c156be477	\\xc30d04090302880f82fee1325b0069d23a01e30cee65dbefc9ac5405b771ea94d87937b4745a68aadcd5fb48156d0f5c78d897d845a899e16cfb0f9bf2c4adc24f929cde948de65a073574	4	1	t	0	\N	2026-06-13 16:08:35.908512-04	2026-06-11 11:51:06.85233-04	2026-06-13 16:08:35.908512-04	2026-06-11 11:51:06.85233-04	f
220bcdac-89f8-4e8b-b911-75f9bbabe9ff	gerente	$2a$12$sIpLd65XAT.7rj3aiJ2PD.kQL5StUTdNG6dyQPYKWO0TodvTap606	Gerente General Supermarket	\\xc30d04090302ecc868bcbfd30c9461d24d0156a1b492903b98a2f79ebb5c525bd1f93300b35b52fced351a1be00cc8ab990af8c7b4f233e7108a9fe70d328c5a726cc0850473e1514f97601632328f33bfb78a48769aee74cad4095e1a0a	\\xc30d04090302ca0b727234c4c03575d23a017625c8292e8a480732c58e9b70946a5e6377de04a74f6eec23a9200d85f41c29b6c4661a3a2faf2aba24c9adc255128a496b30d4b34b25abda	2	\N	t	0	\N	2026-06-13 16:10:36.539962-04	2026-06-11 11:51:06.85233-04	2026-06-13 16:10:36.539962-04	2026-06-11 11:51:06.85233-04	f
9f5f2051-1a46-4431-99aa-c3b44ec53811	cajero_elalto	$2a$12$XxAp4aD27CuVYqn7uai2VOU5TwjumQf6.73Ifd5muphOC90xs2/EW	Cajero Sucursal El Alto	\\xc30d04090302bd2a56c02f1d14917dd252013432a78dffc130bc73153bfb89c65a1e6b91659fa7c7a87aa876d532aebdf91506decee04f973318454614b446fb45a0fa77512fdb90c9122b668797080f9439b6ccb6738a832a6b90918e528b2f318deb	\\xc30d04090302915eaea1f86327a972d23a01c906d6110b291fed5e1e34535f3e33a4202774604866f896e12dfa74cb4173bbb4a90344c673ed477d9bf579dcef8754564dd34ac8fefe8963	4	3	t	0	\N	2026-06-13 16:12:14.838926-04	2026-06-11 11:51:06.85233-04	2026-06-13 16:12:14.838926-04	2026-06-11 11:51:06.85233-04	f
9a733efa-12a0-4f43-a560-aebf811dc11a	almacen_centro	$2a$12$DaBnqhD2FDDhceohU2vDHOXhSdNFVIWYxULk5IS3KSltDf6j.ZGUi	Encargado de Almacén Centro	\\xc30d04090302a43577cba41855136dd251013b1580dddef5f7df1badd2a0c821ae306a7a6d7fe22585fc96d56533f1d9b08d04b4523ed119e5582b21a7be13e54fc5b368b0e3e608df20646df59ad2e84263b14bd1a38372f656821e374c43246b9f	\\xc30d040903027f08f52fd4186c3e70d23a01ab9ca1815f68000aa93b467a523e6b14ba4fb99588a1fb5ad2bfbee7c3cfc98c3edb05a307de565dacb0b2ee63d5a7d5e0a3bf0d860d5008ae	5	1	t	0	\N	2026-06-13 16:12:38.479319-04	2026-06-11 11:51:06.85233-04	2026-06-13 16:12:38.479319-04	2026-06-11 11:51:06.85233-04	f
19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	ia_bot	$2a$12$gd.w9JeH1BxQ0H.gc7/1fO1NcPFsaRVuikkfF4gc2YBLIAi64QDl.	Motor IA de Supermarket	\\xc30d040903022ecd09fc7f005f4876d24701455c7e7604e19149b6a8637bd7ef266da32685b9f99fae9f8d65b7a878ab551426f2d4c4f9a9756561340debee624d6132cf37660dadd403f898696af5f70b5f3a669de6ccd0	\\xc30d0409030238bef8bd63d8fa9275d23a01b15414eebfe0dd49b72dc16308b2f21c98791ae233fe4a7710be08ca619eb5a8e9e15e38bccefeb2b51557613061350a8ce1f80bd02f19f7df	6	\N	t	0	\N	2026-06-13 16:13:04.862445-04	2026-06-11 11:51:06.85233-04	2026-06-13 16:13:04.862445-04	2026-06-11 11:51:06.85233-04	f
\.


--
-- Data for Name: venta_detalle; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.venta_detalle (id_detalle, id_venta, id_producto, cantidad, precio_unitario, subtotal, created_at) FROM stdin;
1	199ffb50-5ed2-477e-87b3-602d3bb2685a	1	2.00	8.50	17.00	2026-06-11 22:24:54.027174-04
2	199ffb50-5ed2-477e-87b3-602d3bb2685a	5	1.00	7.00	7.00	2026-06-11 22:24:54.027174-04
3	38c4d97c-7b44-4109-8f55-0d3760d8c989	2	1.00	7.50	7.50	2026-06-11 22:27:47.434873-04
4	38c4d97c-7b44-4109-8f55-0d3760d8c989	6	1.00	10.00	10.00	2026-06-11 22:27:47.434873-04
5	0c18bf8e-324c-4596-afc8-92dc450cbd44	16	3.00	17.50	52.50	2026-06-12 00:15:04.478586-04
6	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	2	2.00	7.50	15.00	2026-06-12 00:15:23.356919-04
7	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	16	1.00	17.50	17.50	2026-06-12 00:15:23.356919-04
8	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	9	1.00	10.50	10.50	2026-06-12 00:15:23.356919-04
9	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	10	1.00	8.00	8.00	2026-06-12 00:15:23.356919-04
10	277991f7-2ca7-43e7-856f-a411f5d45d0e	12	1.00	6.50	6.50	2026-06-12 00:17:16.78786-04
11	277991f7-2ca7-43e7-856f-a411f5d45d0e	14	1.00	20.00	20.00	2026-06-12 00:17:16.78786-04
12	277991f7-2ca7-43e7-856f-a411f5d45d0e	11	1.00	16.00	16.00	2026-06-12 00:17:16.78786-04
13	277991f7-2ca7-43e7-856f-a411f5d45d0e	6	1.00	10.00	10.00	2026-06-12 00:17:16.78786-04
14	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	10	1.00	8.00	8.00	2026-06-12 00:20:39.015181-04
15	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	9	1.00	10.50	10.50	2026-06-12 00:20:39.015181-04
16	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	16	1.00	17.50	17.50	2026-06-12 00:20:39.015181-04
17	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	17	1.00	18.00	18.00	2026-06-12 00:20:39.015181-04
18	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	12	1.00	6.50	6.50	2026-06-12 00:20:39.015181-04
19	090ae236-2aa4-45e8-9212-388cfc782aee	11	1.00	16.00	16.00	2026-06-12 00:26:06.580766-04
20	090ae236-2aa4-45e8-9212-388cfc782aee	12	1.00	6.50	6.50	2026-06-12 00:26:06.580766-04
21	090ae236-2aa4-45e8-9212-388cfc782aee	19	1.00	5.00	5.00	2026-06-12 00:26:06.580766-04
22	090ae236-2aa4-45e8-9212-388cfc782aee	18	1.00	0.70	0.70	2026-06-12 00:26:06.580766-04
23	dc0b8cbf-2727-4975-a001-f4010a889f68	14	1.00	20.00	20.00	2026-06-12 00:26:14.147878-04
24	dc0b8cbf-2727-4975-a001-f4010a889f68	15	1.00	18.00	18.00	2026-06-12 00:26:14.147878-04
25	dc0b8cbf-2727-4975-a001-f4010a889f68	1	1.00	8.50	8.50	2026-06-12 00:26:14.147878-04
26	dc0b8cbf-2727-4975-a001-f4010a889f68	2	1.00	7.50	7.50	2026-06-12 00:26:14.147878-04
27	8b4e043f-50b1-415d-8e7f-a4b31858fffc	9	1.00	10.50	10.50	2026-06-12 00:30:31.148449-04
28	8b4e043f-50b1-415d-8e7f-a4b31858fffc	16	1.00	17.50	17.50	2026-06-12 00:30:31.148449-04
29	8b4e043f-50b1-415d-8e7f-a4b31858fffc	17	1.00	18.00	18.00	2026-06-12 00:30:31.148449-04
30	8b4e043f-50b1-415d-8e7f-a4b31858fffc	5	1.00	7.00	7.00	2026-06-12 00:30:31.148449-04
31	8b4e043f-50b1-415d-8e7f-a4b31858fffc	7	1.00	24.00	24.00	2026-06-12 00:30:31.148449-04
32	be798220-758b-43c5-9546-5149d40275a7	16	3.00	17.50	52.50	2026-06-12 00:31:02.251429-04
33	be798220-758b-43c5-9546-5149d40275a7	19	1.00	5.00	5.00	2026-06-12 00:31:02.251429-04
34	be798220-758b-43c5-9546-5149d40275a7	12	4.00	6.50	26.00	2026-06-12 00:31:02.251429-04
35	1c5ea7d4-ee25-4163-af2c-de5d8f59bb46	15	1.00	18.00	18.00	2026-06-12 00:31:21.260166-04
36	1c5ea7d4-ee25-4163-af2c-de5d8f59bb46	14	1.00	20.00	20.00	2026-06-12 00:31:21.260166-04
37	255420f2-cdaf-4583-a92f-425d324c4d56	19	1.00	5.00	5.00	2026-06-12 08:41:48.046703-04
38	255420f2-cdaf-4583-a92f-425d324c4d56	12	1.00	6.50	6.50	2026-06-12 08:41:48.046703-04
39	255420f2-cdaf-4583-a92f-425d324c4d56	11	1.00	16.00	16.00	2026-06-12 08:41:48.046703-04
40	255420f2-cdaf-4583-a92f-425d324c4d56	6	1.00	10.00	10.00	2026-06-12 08:41:48.046703-04
41	c8e19133-2280-4d00-9aa9-6f117b2ed085	2	3.00	7.50	22.50	2026-06-12 09:08:01.246131-04
42	c8e19133-2280-4d00-9aa9-6f117b2ed085	10	1.00	8.00	8.00	2026-06-12 09:08:01.246131-04
43	c8e19133-2280-4d00-9aa9-6f117b2ed085	9	1.00	10.50	10.50	2026-06-12 09:08:01.246131-04
44	9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c	4	1.00	12.50	12.50	2026-06-12 09:26:02.504229-04
45	0088d017-91ff-4582-adb3-a470da717a24	11	1.00	16.00	16.00	2026-06-12 11:52:01.454654-04
46	0088d017-91ff-4582-adb3-a470da717a24	6	1.00	10.00	10.00	2026-06-12 11:52:01.454654-04
47	a06a61bf-2f77-40eb-85b3-892a65c45274	6	1.00	10.00	10.00	2026-06-12 11:52:12.044463-04
48	a06a61bf-2f77-40eb-85b3-892a65c45274	12	1.00	6.50	6.50	2026-06-12 11:52:12.044463-04
49	a06a61bf-2f77-40eb-85b3-892a65c45274	19	1.00	5.00	5.00	2026-06-12 11:52:12.044463-04
50	be6144ad-0ffe-41e5-9996-55d2917b2f9d	1	1.00	8.50	8.50	2026-06-12 12:00:49.270609-04
51	be6144ad-0ffe-41e5-9996-55d2917b2f9d	2	1.00	7.50	7.50	2026-06-12 12:00:49.270609-04
52	acb21b3d-9a71-4c15-9951-86b3a17a79fb	19	2.00	5.00	10.00	2026-06-12 12:01:11.121774-04
53	acb21b3d-9a71-4c15-9951-86b3a17a79fb	18	1.00	0.70	0.70	2026-06-12 12:01:11.121774-04
54	fc2936a6-570a-4f7d-82ef-74c3ece132eb	11	1.00	16.00	16.00	2026-06-12 12:09:21.873524-04
55	fc2936a6-570a-4f7d-82ef-74c3ece132eb	12	1.00	6.50	6.50	2026-06-12 12:09:21.873524-04
56	958a1ed8-8938-4d24-9dc2-9c65a69454f1	12	1.00	6.50	6.50	2026-06-12 13:34:54.670455-04
57	b1d200ea-36b5-424a-ae73-7df8e0e19743	12	1.00	6.50	6.50	2026-06-12 14:03:30.795702-04
58	b1d200ea-36b5-424a-ae73-7df8e0e19743	11	1.00	16.00	16.00	2026-06-12 14:03:30.795702-04
59	a2422e01-25dc-40a0-946c-d89073819d60	19	1.00	5.00	5.00	2026-06-12 14:44:01.375199-04
60	a2422e01-25dc-40a0-946c-d89073819d60	12	1.00	6.50	6.50	2026-06-12 14:44:01.375199-04
61	be6bdaa7-9cbc-4daa-97e7-a10cc60876e7	11	1.00	16.00	16.00	2026-06-12 14:48:40.146174-04
62	be6bdaa7-9cbc-4daa-97e7-a10cc60876e7	12	1.00	6.50	6.50	2026-06-12 14:48:40.146174-04
63	046f8ab4-4297-4e05-9fec-de2f18c6c350	12	1.00	6.50	6.50	2026-06-12 14:59:05.722915-04
64	046f8ab4-4297-4e05-9fec-de2f18c6c350	19	1.00	5.00	5.00	2026-06-12 14:59:05.722915-04
65	73eceae4-826e-45f6-b989-ab2c7684686e	6	3.00	10.00	30.00	2026-06-12 15:10:31.963028-04
66	73eceae4-826e-45f6-b989-ab2c7684686e	11	2.00	16.00	32.00	2026-06-12 15:10:31.963028-04
67	faf57763-4fc6-4fbc-9f3a-d3827b24f8c6	12	1.00	6.50	6.50	2026-06-12 15:23:01.325518-04
68	faf57763-4fc6-4fbc-9f3a-d3827b24f8c6	19	1.00	5.00	5.00	2026-06-12 15:23:01.325518-04
69	2157eb2c-6d30-4f6d-9214-390eab355514	12	1.00	6.50	6.50	2026-06-12 16:46:36.469308-04
70	2157eb2c-6d30-4f6d-9214-390eab355514	11	1.00	16.00	16.00	2026-06-12 16:46:36.469308-04
71	552a596d-d877-4513-9ce7-1bf2fd9e3893	11	1.00	16.00	16.00	2026-06-12 16:47:24.586596-04
72	552a596d-d877-4513-9ce7-1bf2fd9e3893	12	1.00	6.50	6.50	2026-06-12 16:47:24.586596-04
73	19eb765d-3107-4aa5-a85d-3f9c90b12f20	13	1.00	4.00	4.00	2026-06-12 16:47:52.84021-04
74	19eb765d-3107-4aa5-a85d-3f9c90b12f20	15	1.00	18.00	18.00	2026-06-12 16:47:52.84021-04
75	19eb765d-3107-4aa5-a85d-3f9c90b12f20	14	1.00	20.00	20.00	2026-06-12 16:47:52.84021-04
76	84a603df-4f01-4ff8-9d3d-f524bf2cb3b6	11	1.00	16.00	16.00	2026-06-12 16:48:25.214126-04
77	84a603df-4f01-4ff8-9d3d-f524bf2cb3b6	6	1.00	10.00	10.00	2026-06-12 16:48:25.214126-04
78	feafab27-2208-40af-8bad-8a013c52103a	12	1.00	6.50	6.50	2026-06-12 17:11:32.623092-04
79	feafab27-2208-40af-8bad-8a013c52103a	19	1.00	5.00	5.00	2026-06-12 17:11:32.623092-04
80	6d0099f1-530b-4374-bf0f-126d1028b79c	6	1.00	10.00	10.00	2026-06-12 17:12:45.461839-04
81	6d0099f1-530b-4374-bf0f-126d1028b79c	11	1.00	16.00	16.00	2026-06-12 17:12:45.461839-04
82	b1486b17-2d50-4cfe-82be-e3812870c394	11	1.00	16.00	16.00	2026-06-12 18:48:01.549003-04
83	b1486b17-2d50-4cfe-82be-e3812870c394	12	1.00	6.50	6.50	2026-06-12 18:48:01.549003-04
84	8113cbfa-009d-4ff3-88fa-e95f712bedf5	12	1.00	6.50	6.50	2026-06-12 18:53:07.30177-04
85	8113cbfa-009d-4ff3-88fa-e95f712bedf5	11	1.00	16.00	16.00	2026-06-12 18:53:07.30177-04
86	a49fdb1b-fbe9-4ee1-ab17-15a337a356b2	11	1.00	16.00	16.00	2026-06-12 19:14:33.798319-04
87	a49fdb1b-fbe9-4ee1-ab17-15a337a356b2	6	1.00	10.00	10.00	2026-06-12 19:14:33.798319-04
88	d1777694-f063-4de4-ad2d-fa6885ed9afa	15	1.00	18.00	18.00	2026-06-12 20:02:34.452827-04
89	d1777694-f063-4de4-ad2d-fa6885ed9afa	14	1.00	20.00	20.00	2026-06-12 20:02:34.452827-04
90	1a0f1b5e-ac77-4887-9c89-7a78fdaca603	11	1.00	16.00	16.00	2026-06-12 20:03:51.345475-04
91	1a0f1b5e-ac77-4887-9c89-7a78fdaca603	12	1.00	6.50	6.50	2026-06-12 20:03:51.345475-04
92	1c24c00b-6c64-4706-bfb0-3bfd54671178	1	2.00	8.50	17.00	2026-06-12 21:17:37.349456-04
93	1c24c00b-6c64-4706-bfb0-3bfd54671178	5	1.00	7.00	7.00	2026-06-12 21:17:37.349456-04
94	dd4828e3-ce9d-47ce-af60-e05b9f9465ed	6	1.00	10.00	10.00	2026-06-12 21:38:51.171469-04
95	dd4828e3-ce9d-47ce-af60-e05b9f9465ed	11	1.00	16.00	16.00	2026-06-12 21:38:51.171469-04
96	56932c98-e4c8-4aed-98c5-bd583d7a038c	10	1.00	8.00	8.00	2026-06-12 23:14:38.359105-04
97	56932c98-e4c8-4aed-98c5-bd583d7a038c	16	1.00	17.50	17.50	2026-06-12 23:14:38.359105-04
98	d49d8c29-7795-41d3-98a4-45241f33fb8a	11	1.00	16.00	16.00	2026-06-12 23:17:45.042809-04
99	d49d8c29-7795-41d3-98a4-45241f33fb8a	12	1.00	6.50	6.50	2026-06-12 23:17:45.042809-04
100	d49d8c29-7795-41d3-98a4-45241f33fb8a	19	2.00	5.00	10.00	2026-06-12 23:17:45.042809-04
101	d49d8c29-7795-41d3-98a4-45241f33fb8a	18	1.00	0.70	0.70	2026-06-12 23:17:45.042809-04
102	d3d6f4e6-1902-44c3-b708-835e8a702b51	12	1.00	6.50	6.50	2026-06-12 23:23:14.248966-04
103	d3d6f4e6-1902-44c3-b708-835e8a702b51	18	1.00	0.70	0.70	2026-06-12 23:23:14.248966-04
104	d3d6f4e6-1902-44c3-b708-835e8a702b51	19	1.00	5.00	5.00	2026-06-12 23:23:14.248966-04
105	800651ca-35da-47ca-8c3a-9440a5d16d86	20	1.00	30.00	30.00	2026-06-12 23:24:22.002705-04
106	800651ca-35da-47ca-8c3a-9440a5d16d86	3	1.00	4.80	4.80	2026-06-12 23:24:22.002705-04
107	800651ca-35da-47ca-8c3a-9440a5d16d86	17	1.00	18.00	18.00	2026-06-12 23:24:22.002705-04
108	52ba9653-6aa9-463c-aac0-a43dc059cb66	12	1.00	6.50	6.50	2026-06-13 15:52:26.770863-04
109	52ba9653-6aa9-463c-aac0-a43dc059cb66	11	1.00	16.00	16.00	2026-06-13 15:52:26.770863-04
110	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	19	1.00	5.00	5.00	2026-06-13 15:52:56.530564-04
111	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	12	1.00	6.50	6.50	2026-06-13 15:52:56.530564-04
112	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	18	1.00	0.70	0.70	2026-06-13 15:52:56.530564-04
113	7e39dde2-4809-4992-857c-03d9b3e91043	11	1.00	16.00	16.00	2026-06-13 15:59:03.589662-04
114	7e39dde2-4809-4992-857c-03d9b3e91043	12	1.00	6.50	6.50	2026-06-13 15:59:03.589662-04
115	7e39dde2-4809-4992-857c-03d9b3e91043	19	1.00	5.00	5.00	2026-06-13 15:59:03.589662-04
116	759f4f61-080d-443b-aa82-995590bfc1d9	11	1.00	16.00	16.00	2026-06-13 16:07:58.268597-04
117	759f4f61-080d-443b-aa82-995590bfc1d9	12	1.00	6.50	6.50	2026-06-13 16:07:58.268597-04
118	759f4f61-080d-443b-aa82-995590bfc1d9	19	1.00	5.00	5.00	2026-06-13 16:07:58.268597-04
119	a3cfbfa6-177c-410e-98d6-a3b318e514d0	11	1.00	16.00	16.00	2026-06-13 16:09:05.1159-04
120	a3cfbfa6-177c-410e-98d6-a3b318e514d0	12	1.00	6.50	6.50	2026-06-13 16:09:05.1159-04
\.


--
-- Data for Name: ventas; Type: TABLE DATA; Schema: app; Owner: postgres
--

COPY app.ventas (id_venta, id_sucursal, id_caja, id_cliente, id_cajero, fecha, subtotal, descuento, impuesto, total, metodo_pago, estado, observacion, created_at, updated_at) FROM stdin;
199ffb50-5ed2-477e-87b3-602d3bb2685a	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-11 22:24:54.027174-04	24.00	0.00	3.12	24.00	EFECTIVO	COMPLETADA	\N	2026-06-11 22:24:54.027174-04	2026-06-11 22:24:54.027174-04
38c4d97c-7b44-4109-8f55-0d3760d8c989	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-11 22:27:47.434873-04	17.50	0.00	2.28	17.50	EFECTIVO	COMPLETADA	\N	2026-06-11 22:27:47.434873-04	2026-06-11 22:27:47.434873-04
0c18bf8e-324c-4596-afc8-92dc450cbd44	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:15:04.478586-04	52.50	0.00	6.83	52.50	EFECTIVO	COMPLETADA	\N	2026-06-12 00:15:04.478586-04	2026-06-12 00:15:04.478586-04
e1208685-6ea5-4f9a-8fe0-6bb27d67616e	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:15:23.356919-04	51.00	0.00	6.63	51.00	EFECTIVO	COMPLETADA	\N	2026-06-12 00:15:23.356919-04	2026-06-12 00:15:23.356919-04
277991f7-2ca7-43e7-856f-a411f5d45d0e	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:17:16.78786-04	52.50	0.00	6.83	52.50	EFECTIVO	COMPLETADA	\N	2026-06-12 00:17:16.78786-04	2026-06-12 00:17:16.78786-04
41d6c0a6-50ed-49b4-8d22-674de6cf9dad	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:20:39.015181-04	60.50	0.00	7.87	60.50	EFECTIVO	COMPLETADA	\N	2026-06-12 00:20:39.015181-04	2026-06-12 00:20:39.015181-04
090ae236-2aa4-45e8-9212-388cfc782aee	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:26:06.580766-04	28.20	0.00	3.67	28.20	EFECTIVO	COMPLETADA	\N	2026-06-12 00:26:06.580766-04	2026-06-12 00:26:06.580766-04
dc0b8cbf-2727-4975-a001-f4010a889f68	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:26:14.147878-04	54.00	0.00	7.02	54.00	EFECTIVO	COMPLETADA	\N	2026-06-12 00:26:14.147878-04	2026-06-12 00:26:14.147878-04
8b4e043f-50b1-415d-8e7f-a4b31858fffc	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:30:31.148449-04	77.00	0.00	10.01	77.00	EFECTIVO	COMPLETADA	\N	2026-06-12 00:30:31.148449-04	2026-06-12 00:30:31.148449-04
be798220-758b-43c5-9546-5149d40275a7	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:31:02.251429-04	83.50	0.00	10.86	83.50	EFECTIVO	COMPLETADA	\N	2026-06-12 00:31:02.251429-04	2026-06-12 00:31:02.251429-04
1c5ea7d4-ee25-4163-af2c-de5d8f59bb46	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 00:31:21.260166-04	38.00	0.00	4.94	38.00	EFECTIVO	COMPLETADA	\N	2026-06-12 00:31:21.260166-04	2026-06-12 00:31:21.260166-04
255420f2-cdaf-4583-a92f-425d324c4d56	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 08:41:48.046703-04	37.50	0.00	4.88	37.50	EFECTIVO	COMPLETADA	\N	2026-06-12 08:41:48.046703-04	2026-06-12 08:41:48.046703-04
c8e19133-2280-4d00-9aa9-6f117b2ed085	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 09:08:01.246131-04	41.00	0.00	5.33	41.00	EFECTIVO	COMPLETADA	\N	2026-06-12 09:08:01.246131-04	2026-06-12 09:08:01.246131-04
9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 09:26:02.504229-04	12.50	0.00	1.63	12.50	EFECTIVO	COMPLETADA	\N	2026-06-12 09:26:02.504229-04	2026-06-12 09:26:02.504229-04
0088d017-91ff-4582-adb3-a470da717a24	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 11:52:01.454654-04	26.00	0.00	3.38	26.00	EFECTIVO	COMPLETADA	\N	2026-06-12 11:52:01.454654-04	2026-06-12 11:52:01.454654-04
a06a61bf-2f77-40eb-85b3-892a65c45274	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 11:52:12.044463-04	21.50	0.00	2.80	21.50	EFECTIVO	COMPLETADA	\N	2026-06-12 11:52:12.044463-04	2026-06-12 11:52:12.044463-04
be6144ad-0ffe-41e5-9996-55d2917b2f9d	2	3	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 12:00:49.270609-04	16.00	0.00	2.08	16.00	EFECTIVO	COMPLETADA	\N	2026-06-12 12:00:49.270609-04	2026-06-12 12:00:49.270609-04
acb21b3d-9a71-4c15-9951-86b3a17a79fb	3	5	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 12:01:11.121774-04	10.70	0.00	1.39	10.70	EFECTIVO	COMPLETADA	\N	2026-06-12 12:01:11.121774-04	2026-06-12 12:01:11.121774-04
fc2936a6-570a-4f7d-82ef-74c3ece132eb	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 12:09:21.873524-04	22.50	0.00	2.93	22.50	EFECTIVO	COMPLETADA	\N	2026-06-12 12:09:21.873524-04	2026-06-12 12:09:21.873524-04
958a1ed8-8938-4d24-9dc2-9c65a69454f1	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 13:34:54.670455-04	6.50	0.00	0.85	6.50	EFECTIVO	COMPLETADA	\N	2026-06-12 13:34:54.670455-04	2026-06-12 13:34:54.670455-04
b1d200ea-36b5-424a-ae73-7df8e0e19743	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:03:30.795702-04	22.50	0.00	2.93	22.50	EFECTIVO	COMPLETADA	\N	2026-06-12 14:03:30.795702-04	2026-06-12 14:03:30.795702-04
a2422e01-25dc-40a0-946c-d89073819d60	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:44:01.375199-04	11.50	0.00	1.50	11.50	EFECTIVO	COMPLETADA	\N	2026-06-12 14:44:01.375199-04	2026-06-12 14:44:01.375199-04
be6bdaa7-9cbc-4daa-97e7-a10cc60876e7	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:48:40.146174-04	22.50	0.00	2.93	22.50	TRANSFERENCIA	COMPLETADA	\N	2026-06-12 14:48:40.146174-04	2026-06-12 14:48:40.146174-04
046f8ab4-4297-4e05-9fec-de2f18c6c350	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 14:59:05.722915-04	11.50	0.00	1.50	11.50	EFECTIVO	COMPLETADA	\N	2026-06-12 14:59:05.722915-04	2026-06-12 14:59:05.722915-04
73eceae4-826e-45f6-b989-ab2c7684686e	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 15:10:31.963028-04	62.00	0.00	8.06	62.00	EFECTIVO	COMPLETADA	\N	2026-06-12 15:10:31.963028-04	2026-06-12 15:10:31.963028-04
faf57763-4fc6-4fbc-9f3a-d3827b24f8c6	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 15:23:01.325518-04	11.50	0.00	1.50	11.50	EFECTIVO	COMPLETADA	\N	2026-06-12 15:23:01.325518-04	2026-06-12 15:23:01.325518-04
2157eb2c-6d30-4f6d-9214-390eab355514	2	3	\N	8bb51c66-7b65-4b6e-8412-e548133f3e4a	2026-06-12 16:46:36.469308-04	22.50	0.00	2.93	22.50	EFECTIVO	COMPLETADA	\N	2026-06-12 16:46:36.469308-04	2026-06-12 16:46:36.469308-04
552a596d-d877-4513-9ce7-1bf2fd9e3893	3	5	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 16:47:24.586596-04	22.50	0.00	2.93	22.50	EFECTIVO	COMPLETADA	\N	2026-06-12 16:47:24.586596-04	2026-06-12 16:47:24.586596-04
19eb765d-3107-4aa5-a85d-3f9c90b12f20	2	3	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 16:47:52.84021-04	42.00	0.00	5.46	42.00	EFECTIVO	COMPLETADA	\N	2026-06-12 16:47:52.84021-04	2026-06-12 16:47:52.84021-04
84a603df-4f01-4ff8-9d3d-f524bf2cb3b6	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 16:48:25.214126-04	26.00	0.00	3.38	26.00	EFECTIVO	COMPLETADA	\N	2026-06-12 16:48:25.214126-04	2026-06-12 16:48:25.214126-04
feafab27-2208-40af-8bad-8a013c52103a	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 17:11:32.623092-04	11.50	0.00	1.50	11.50	EFECTIVO	COMPLETADA	\N	2026-06-12 17:11:32.623092-04	2026-06-12 17:11:32.623092-04
6d0099f1-530b-4374-bf0f-126d1028b79c	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 17:12:45.461839-04	26.00	0.00	3.38	26.00	EFECTIVO	COMPLETADA	\N	2026-06-12 17:12:45.461839-04	2026-06-12 17:12:45.461839-04
b1486b17-2d50-4cfe-82be-e3812870c394	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 18:48:01.549003-04	22.50	0.00	2.93	22.50	EFECTIVO	COMPLETADA	\N	2026-06-12 18:48:01.549003-04	2026-06-12 18:48:01.549003-04
8113cbfa-009d-4ff3-88fa-e95f712bedf5	2	3	\N	8bb51c66-7b65-4b6e-8412-e548133f3e4a	2026-06-12 18:53:07.30177-04	22.50	0.00	2.93	22.50	EFECTIVO	COMPLETADA	\N	2026-06-12 18:53:07.30177-04	2026-06-12 18:53:07.30177-04
a49fdb1b-fbe9-4ee1-ab17-15a337a356b2	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 19:14:33.798319-04	26.00	0.00	3.38	26.00	TARJETA	COMPLETADA	\N	2026-06-12 19:14:33.798319-04	2026-06-12 19:14:33.798319-04
d1777694-f063-4de4-ad2d-fa6885ed9afa	2	3	\N	8bb51c66-7b65-4b6e-8412-e548133f3e4a	2026-06-12 20:02:34.452827-04	38.00	0.00	4.94	38.00	EFECTIVO	COMPLETADA	\N	2026-06-12 20:02:34.452827-04	2026-06-12 20:02:34.452827-04
1a0f1b5e-ac77-4887-9c89-7a78fdaca603	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 20:03:51.345475-04	22.50	0.00	2.93	22.50	EFECTIVO	COMPLETADA	\N	2026-06-12 20:03:51.345475-04	2026-06-12 20:03:51.345475-04
1c24c00b-6c64-4706-bfb0-3bfd54671178	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 21:17:37.349456-04	24.00	0.00	3.12	24.00	EFECTIVO	COMPLETADA	\N	2026-06-12 21:17:37.349456-04	2026-06-12 21:17:37.349456-04
dd4828e3-ce9d-47ce-af60-e05b9f9465ed	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-12 21:38:51.171469-04	26.00	0.00	3.38	26.00	EFECTIVO	COMPLETADA	\N	2026-06-12 21:38:51.171469-04	2026-06-12 21:38:51.171469-04
56932c98-e4c8-4aed-98c5-bd583d7a038c	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:14:38.359105-04	25.50	0.00	3.32	25.50	QR	COMPLETADA	\N	2026-06-12 23:14:38.359105-04	2026-06-12 23:14:38.359105-04
d49d8c29-7795-41d3-98a4-45241f33fb8a	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:17:45.042809-04	33.20	0.00	4.32	33.20	EFECTIVO	COMPLETADA	\N	2026-06-12 23:17:45.042809-04	2026-06-12 23:17:45.042809-04
d3d6f4e6-1902-44c3-b708-835e8a702b51	1	2	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:23:14.248966-04	12.20	0.00	1.59	12.20	EFECTIVO	COMPLETADA	\N	2026-06-12 23:23:14.248966-04	2026-06-12 23:23:14.248966-04
800651ca-35da-47ca-8c3a-9440a5d16d86	1	1	\N	d59131e8-889f-4620-a173-69299bf7ce0e	2026-06-12 23:24:22.002705-04	52.80	0.00	6.86	52.80	TARJETA	COMPLETADA	\N	2026-06-12 23:24:22.002705-04	2026-06-12 23:24:22.002705-04
52ba9653-6aa9-463c-aac0-a43dc059cb66	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:52:26.770863-04	22.50	0.00	2.93	22.50	EFECTIVO	COMPLETADA	\N	2026-06-13 15:52:26.770863-04	2026-06-13 15:52:26.770863-04
5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:52:56.530564-04	12.20	0.00	1.59	12.20	EFECTIVO	COMPLETADA	\N	2026-06-13 15:52:56.530564-04	2026-06-13 15:52:56.530564-04
7e39dde2-4809-4992-857c-03d9b3e91043	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 15:59:03.589662-04	27.50	0.00	3.58	27.50	TARJETA	COMPLETADA	\N	2026-06-13 15:59:03.589662-04	2026-06-13 15:59:03.589662-04
759f4f61-080d-443b-aa82-995590bfc1d9	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 16:07:58.268597-04	27.50	0.00	3.58	27.50	TARJETA	COMPLETADA	\N	2026-06-13 16:07:58.268597-04	2026-06-13 16:07:58.268597-04
a3cfbfa6-177c-410e-98d6-a3b318e514d0	1	1	\N	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	2026-06-13 16:09:05.1159-04	22.50	0.00	2.93	22.50	EFECTIVO	COMPLETADA	\N	2026-06-13 16:09:05.1159-04	2026-06-13 16:09:05.1159-04
\.


--
-- Data for Name: eventos; Type: TABLE DATA; Schema: audit; Owner: postgres
--

COPY audit.eventos (id_evento, fecha, usuario_db, usuario_app, rol_app, sucursal_app, esquema, tabla, operacion, fila_pk, datos_antes, datos_despues, ip, observacion, hash_anterior, hash_evento, criticidad) FROM stdin;
92	2026-06-11 11:51:42.115306-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": null, "last_login_at": null, "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T11:51:42.115306-04:00", "id_sucursal": null, "last_login_at": null, "bloqueado_hasta": "2026-06-11T12:06:42.115306-04:00", "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	32cf9b26a5a6c2af83113e7df3573a1234dead5ae82082cc1645c47da74e6a7f	761a0c1541b39fa3e96c6fa79e8bceb1960c00f66f330abb2d3eb6ce7b30cc68	ALTA
93	2026-06-11 11:56:08.173372-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T11:51:42.115306-04:00", "id_sucursal": null, "last_login_at": null, "bloqueado_hasta": "2026-06-11T12:06:42.115306-04:00", "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T11:56:08.173372-04:00", "id_sucursal": null, "last_login_at": null, "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	761a0c1541b39fa3e96c6fa79e8bceb1960c00f66f330abb2d3eb6ce7b30cc68	19bfb4237c15f8f45598a88054b78b71f50ae48f28fdce663ff8fda9681281ac	ALTA
94	2026-06-11 11:56:37.556151-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T11:56:08.173372-04:00", "id_sucursal": null, "last_login_at": null, "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T11:56:37.556151-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T11:56:37.556151-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	19bfb4237c15f8f45598a88054b78b71f50ae48f28fdce663ff8fda9681281ac	0024f715e7b85b197face3be22839d08165946bcb51d502a9dfde0b79605164d	ALTA
100	2026-06-11 18:36:36.750169-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:36:10.286472-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:36:10.286472-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:36:36.750169-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:36:36.750169-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	bcab1083e97f15a6e72c8b219ae3c488d8b2ea195149f6eb997a438de9da0943	bc13fded9577f54900a2b91e47e7d1aa1b09ab864005195aafa14e68a9657d04	ALTA
101	2026-06-11 18:36:38.602283-04	postgres	admin	ADMIN	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:36:36.750169-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:36:36.750169-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:36:38.602283-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:36:38.602283-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	bc13fded9577f54900a2b91e47e7d1aa1b09ab864005195aafa14e68a9657d04	513a43185c45b8edc0e2cdba5c7195cd9f8f251d4f3a7eb4a09c7b836908ecb7	ALTA
108	2026-06-11 19:33:10.115032-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:26:35.190435-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:26:35.190435-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:33:10.115032-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:33:10.115032-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	eb16bcbbeda79089a4a6b24e28e32b41cf696d1740d4b2491ba3ec97b08db5e7	869045169b556906ec0ca5b1325637c8527a8b556b9d8ccf67634c44249db587	ALTA
134	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	\N	{"cantidad": 2.00, "id_venta": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "subtotal": 15.00, "created_at": "2026-06-12T00:15:23.356919-04:00", "id_detalle": 6, "id_producto": 2, "precio_unitario": 7.50}	::1	\N	669d547e16e38a7e2c26d44e16fdce7b5d26acd177230e7bb7aa474353e4b458	b784cbafae62ab3d70c59488907967670932a89377e47df2d6df75a2206b7ae7	NORMAL
95	2026-06-11 12:41:39.433925-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T11:56:37.556151-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T11:56:37.556151-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T12:41:39.433925-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T12:41:39.433925-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	0024f715e7b85b197face3be22839d08165946bcb51d502a9dfde0b79605164d	6885d27960bfd9531ef9199bf87e2c8aac04fc196291c6a842b9c6f1f33c2d67	ALTA
102	2026-06-11 19:14:23.349919-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:36:38.602283-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:36:38.602283-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:14:23.349919-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:14:23.349919-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	513a43185c45b8edc0e2cdba5c7195cd9f8f251d4f3a7eb4a09c7b836908ecb7	617fa8214720e3c3ec6cc2b1def51fa62bcb308116ec2c6fde6d825bf2db6148	ALTA
109	2026-06-11 21:05:54.459467-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:33:10.115032-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:33:10.115032-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T21:05:54.459467-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T21:05:54.459467-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	869045169b556906ec0ca5b1325637c8527a8b556b9d8ccf67634c44249db587	f9c25159f30f5c7667de41cac6d83521687831d7e7a4ad3ab0e1d91c9760dac1	ALTA
125	2026-06-11 22:27:47.434873-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	38c4d97c-7b44-4109-8f55-0d3760d8c989	{"fecha": "2026-06-11T22:27:47.434873-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "38c4d97c-7b44-4109-8f55-0d3760d8c989", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-11T22:27:47.434873-04:00", "id_cliente": null, "updated_at": "2026-06-11T22:27:47.434873-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-11T22:27:47.434873-04:00", "total": 17.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "38c4d97c-7b44-4109-8f55-0d3760d8c989", "impuesto": 2.28, "subtotal": 17.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-11T22:27:47.434873-04:00", "id_cliente": null, "updated_at": "2026-06-11T22:27:47.434873-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	f4e824b95f6b788a054697a9f2f54511e1b5712c420a40ac67c0a7d4b8c0b0c6	2eb098fdee21be2fc5b558ee4913c451ad4ee3b09d5268f627c15789638066bf	ALTA
127	2026-06-11 23:26:45.051914-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T22:32:17.457506-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T22:32:17.457506-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T23:26:45.051914-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T23:26:45.051914-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	fec3be99f84abd974b63d3e77599745ece33fed19f6bfe70dddfcb5e64dad7eb	1c0d5734cae787223e2c5f188afcb9922e6bd4f46983494f682f95759f60a63b	ALTA
131	2026-06-12 00:15:04.478586-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	16	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:15:04.478586-04:00", "cantidad": 3.00, "referencia": "0c18bf8e-324c-4596-afc8-92dc450cbd44", "descripcion": "Salida automática por venta", "id_producto": 16, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 5, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	9afaf9b2cdd417739f0fdc240430156ce4f9feeb07207048f8238d601c410d3c	a4046d427eeeb8e107b9efd25ff5461c0130acb2a2d20fc7d5f1b66ac279d2ab	ALTA
133	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	\N	{"fecha": "2026-06-12T00:15:23.356919-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:15:23.356919-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	0b4dc96a92e09766d6aeacac57b9d6ddcbbc740471023f141cb321718a5e3d49	669d547e16e38a7e2c26d44e16fdce7b5d26acd177230e7bb7aa474353e4b458	ALTA
96	2026-06-11 18:02:40.147486-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T12:41:39.433925-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T12:41:39.433925-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:02:40.147486-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:02:40.147486-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	6885d27960bfd9531ef9199bf87e2c8aac04fc196291c6a842b9c6f1f33c2d67	6caa7cef9d907c0011521f378e37735f51ed507f7d612e63c0421a23902daad4	ALTA
103	2026-06-11 19:21:57.627451-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": 1, "last_login_at": null, "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-11T19:21:57.627451-04:00", "id_sucursal": 1, "last_login_at": "2026-06-11T19:21:57.627451-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	617fa8214720e3c3ec6cc2b1def51fa62bcb308116ec2c6fde6d825bf2db6148	db2d575f76e8931f7dad716803539b2a455e69a39d4c88e8e07c1bbad01e7101	ALTA
110	2026-06-11 22:24:54.027174-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	199ffb50-5ed2-477e-87b3-602d3bb2685a	\N	{"fecha": "2026-06-11T22:24:54.027174-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "199ffb50-5ed2-477e-87b3-602d3bb2685a", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-11T22:24:54.027174-04:00", "id_cliente": null, "updated_at": "2026-06-11T22:24:54.027174-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	f9c25159f30f5c7667de41cac6d83521687831d7e7a4ad3ab0e1d91c9760dac1	0e1fbb30027f4189676920539b222634f0c5c85370368bfb242b66b70553a297	ALTA
111	2026-06-11 22:24:54.027174-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	199ffb50-5ed2-477e-87b3-602d3bb2685a	\N	{"cantidad": 2.00, "id_venta": "199ffb50-5ed2-477e-87b3-602d3bb2685a", "subtotal": 17.00, "created_at": "2026-06-11T22:24:54.027174-04:00", "id_detalle": 1, "id_producto": 1, "precio_unitario": 8.50}	::1	\N	0e1fbb30027f4189676920539b222634f0c5c85370368bfb242b66b70553a297	96d56d2b6d55a702cef58f799ab078212ee1e66ff1face53b3a950a1f0124112	NORMAL
112	2026-06-11 22:24:54.027174-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	1	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 1, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T22:24:54.027174-04:00", "id_producto": 1, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	96d56d2b6d55a702cef58f799ab078212ee1e66ff1face53b3a950a1f0124112	ff2d1ceaf76d49619fec32861deb3d5aad032886913011f4e28667e0c569bcf9	ALTA
113	2026-06-11 22:24:54.027174-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	1	\N	{"tipo": "VENTA", "fecha": "2026-06-11T22:24:54.027174-04:00", "cantidad": 2.00, "referencia": "199ffb50-5ed2-477e-87b3-602d3bb2685a", "descripcion": "Salida automática por venta", "id_producto": 1, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 1, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	ff2d1ceaf76d49619fec32861deb3d5aad032886913011f4e28667e0c569bcf9	cb2c689f1c5e0c2d236cbcf01d46ee8c25b80b218eb7d9c66dfd2e442faf90c6	ALTA
114	2026-06-11 22:24:54.027174-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	199ffb50-5ed2-477e-87b3-602d3bb2685a	\N	{"cantidad": 1.00, "id_venta": "199ffb50-5ed2-477e-87b3-602d3bb2685a", "subtotal": 7.00, "created_at": "2026-06-11T22:24:54.027174-04:00", "id_detalle": 2, "id_producto": 5, "precio_unitario": 7.00}	::1	\N	cb2c689f1c5e0c2d236cbcf01d46ee8c25b80b218eb7d9c66dfd2e442faf90c6	344b70f39499be8c4008e11679db99247e7aec9f1ab46877cac36871e0701e34	NORMAL
115	2026-06-11 22:24:54.027174-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	5	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 5, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T22:24:54.027174-04:00", "id_producto": 5, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	344b70f39499be8c4008e11679db99247e7aec9f1ab46877cac36871e0701e34	ef6203ae7f54dac80ce87d8c05de78e2525a26b980d94003970f1d3330b42f16	ALTA
116	2026-06-11 22:24:54.027174-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	5	\N	{"tipo": "VENTA", "fecha": "2026-06-11T22:24:54.027174-04:00", "cantidad": 1.00, "referencia": "199ffb50-5ed2-477e-87b3-602d3bb2685a", "descripcion": "Salida automática por venta", "id_producto": 5, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 2, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	ef6203ae7f54dac80ce87d8c05de78e2525a26b980d94003970f1d3330b42f16	2b68d98c2ffda0ea942dd37612be303f3300973179cd7a63698377678b311308	ALTA
128	2026-06-12 00:15:04.478586-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	0c18bf8e-324c-4596-afc8-92dc450cbd44	\N	{"fecha": "2026-06-12T00:15:04.478586-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "0c18bf8e-324c-4596-afc8-92dc450cbd44", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:15:04.478586-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:15:04.478586-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	1c0d5734cae787223e2c5f188afcb9922e6bd4f46983494f682f95759f60a63b	7152e72b72aeb5b6dad3ac57044c1b1bdaef08b98246768ad0ba6615f719f987	ALTA
97	2026-06-11 18:03:01.276049-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:02:40.147486-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:02:40.147486-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:03:01.276049-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:03:01.276049-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	6caa7cef9d907c0011521f378e37735f51ed507f7d612e63c0421a23902daad4	2ad29b48471f6ac301cccd1e903f99769ac9e0634d820e2d28394fc0952ed472	ALTA
104	2026-06-11 19:24:49.495312-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:14:23.349919-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:14:23.349919-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:24:49.495312-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:24:49.495312-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	db2d575f76e8931f7dad716803539b2a455e69a39d4c88e8e07c1bbad01e7101	ffccbbf500f4d6f57276d440646adc7597479d279122a30889fb9f2de5f4bcb1	ALTA
105	2026-06-11 19:24:53.334347-04	postgres	admin	ADMIN	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:24:49.495312-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:24:49.495312-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:24:53.334347-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:24:53.334347-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	ffccbbf500f4d6f57276d440646adc7597479d279122a30889fb9f2de5f4bcb1	c45ddf9b60fbe8898881778cf9998694b3a87e13bfe7dce760176c4bf9cc4d83	ALTA
117	2026-06-11 22:24:54.027174-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	199ffb50-5ed2-477e-87b3-602d3bb2685a	{"fecha": "2026-06-11T22:24:54.027174-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "199ffb50-5ed2-477e-87b3-602d3bb2685a", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-11T22:24:54.027174-04:00", "id_cliente": null, "updated_at": "2026-06-11T22:24:54.027174-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-11T22:24:54.027174-04:00", "total": 24.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "199ffb50-5ed2-477e-87b3-602d3bb2685a", "impuesto": 3.12, "subtotal": 24.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-11T22:24:54.027174-04:00", "id_cliente": null, "updated_at": "2026-06-11T22:24:54.027174-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	2b68d98c2ffda0ea942dd37612be303f3300973179cd7a63698377678b311308	4b52eda00b081c5ddc9079ed61276d1d93f2ca6d17b384f71698587b6f61f214	ALTA
126	2026-06-11 22:32:17.457506-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T21:05:54.459467-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T21:05:54.459467-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T22:32:17.457506-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T22:32:17.457506-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	2eb098fdee21be2fc5b558ee4913c451ad4ee3b09d5268f627c15789638066bf	fec3be99f84abd974b63d3e77599745ece33fed19f6bfe70dddfcb5e64dad7eb	ALTA
129	2026-06-12 00:15:04.478586-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	0c18bf8e-324c-4596-afc8-92dc450cbd44	\N	{"cantidad": 3.00, "id_venta": "0c18bf8e-324c-4596-afc8-92dc450cbd44", "subtotal": 52.50, "created_at": "2026-06-12T00:15:04.478586-04:00", "id_detalle": 5, "id_producto": 16, "precio_unitario": 17.50}	::1	\N	7152e72b72aeb5b6dad3ac57044c1b1bdaef08b98246768ad0ba6615f719f987	aec7dc9125ee75f3eb2fc141a0b583fdbbc9788903fe0162e0541d837917045a	NORMAL
130	2026-06-12 00:15:04.478586-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	16	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:15:04.478586-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	aec7dc9125ee75f3eb2fc141a0b583fdbbc9788903fe0162e0541d837917045a	9afaf9b2cdd417739f0fdc240430156ce4f9feeb07207048f8238d601c410d3c	ALTA
98	2026-06-11 18:23:21.075883-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:03:01.276049-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:03:01.276049-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:23:21.075883-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:23:21.075883-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	2ad29b48471f6ac301cccd1e903f99769ac9e0634d820e2d28394fc0952ed472	3fae12a843db990d952ee4c7d032bb14a7f2d9a4f534771a358f8b196a58272f	ALTA
106	2026-06-11 19:26:33.40348-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:24:53.334347-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:24:53.334347-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:26:33.40348-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:26:33.40348-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	c45ddf9b60fbe8898881778cf9998694b3a87e13bfe7dce760176c4bf9cc4d83	0e3e79a433c80a62a87ea8cc478a7951b57997138e3af6e727b1c0d63dd260a2	ALTA
107	2026-06-11 19:26:35.190435-04	postgres	admin	ADMIN	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:26:33.40348-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:26:33.40348-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T19:26:35.190435-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T19:26:35.190435-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	0e3e79a433c80a62a87ea8cc478a7951b57997138e3af6e727b1c0d63dd260a2	eb16bcbbeda79089a4a6b24e28e32b41cf696d1740d4b2491ba3ec97b08db5e7	ALTA
118	2026-06-11 22:27:47.434873-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	38c4d97c-7b44-4109-8f55-0d3760d8c989	\N	{"fecha": "2026-06-11T22:27:47.434873-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "38c4d97c-7b44-4109-8f55-0d3760d8c989", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-11T22:27:47.434873-04:00", "id_cliente": null, "updated_at": "2026-06-11T22:27:47.434873-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	4b52eda00b081c5ddc9079ed61276d1d93f2ca6d17b384f71698587b6f61f214	1ea866752e278006d93a4d782352b38b77e2874c546168cb01855174020838bd	ALTA
119	2026-06-11 22:27:47.434873-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	38c4d97c-7b44-4109-8f55-0d3760d8c989	\N	{"cantidad": 1.00, "id_venta": "38c4d97c-7b44-4109-8f55-0d3760d8c989", "subtotal": 7.50, "created_at": "2026-06-11T22:27:47.434873-04:00", "id_detalle": 3, "id_producto": 2, "precio_unitario": 7.50}	::1	\N	1ea866752e278006d93a4d782352b38b77e2874c546168cb01855174020838bd	933f121865b0203707966c6bbcc81d58338abb41930f20a9cb3c0d252ad77bd7	NORMAL
120	2026-06-11 22:27:47.434873-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	2	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 2, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T22:27:47.434873-04:00", "id_producto": 2, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	933f121865b0203707966c6bbcc81d58338abb41930f20a9cb3c0d252ad77bd7	61e96a848ec5e3b78d53b02b27473e8fbeff922672658462b166331df3859c6a	ALTA
121	2026-06-11 22:27:47.434873-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	2	\N	{"tipo": "VENTA", "fecha": "2026-06-11T22:27:47.434873-04:00", "cantidad": 1.00, "referencia": "38c4d97c-7b44-4109-8f55-0d3760d8c989", "descripcion": "Salida automática por venta", "id_producto": 2, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 3, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	61e96a848ec5e3b78d53b02b27473e8fbeff922672658462b166331df3859c6a	a156dd0c53fd9432eefe5f724fbdbfcdeb751e3b4287c156245d09f7fcac3ae7	ALTA
122	2026-06-11 22:27:47.434873-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	38c4d97c-7b44-4109-8f55-0d3760d8c989	\N	{"cantidad": 1.00, "id_venta": "38c4d97c-7b44-4109-8f55-0d3760d8c989", "subtotal": 10.00, "created_at": "2026-06-11T22:27:47.434873-04:00", "id_detalle": 4, "id_producto": 6, "precio_unitario": 10.00}	::1	\N	a156dd0c53fd9432eefe5f724fbdbfcdeb751e3b4287c156245d09f7fcac3ae7	47104b326600deac667ae73c27e12a1f612417c01021df3e4a4b57b92f4ef59e	NORMAL
16	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	8	\N	{"activo": true, "nombre": "Agua Mineral 2L", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Agua mineral sin gas", "id_producto": 8, "codigo_barra": "775000000008", "id_categoria": 3, "id_proveedor": 3, "precio_venta": 5.00, "precio_compra": 3.00, "unidad_medida": "botella"}	::1	\N	1bbb448b0dbbed17a41ad7c410fbc6573e61b23ef9cbcad33bc5aa988a307981	a7254c580d911390856d4c92805084bbe8fb2b41071466a0b7cfe44101de6f39	NORMAL
99	2026-06-11 18:36:10.286472-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:23:21.075883-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:23:21.075883-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T18:36:10.286472-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T18:36:10.286472-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	3fae12a843db990d952ee4c7d032bb14a7f2d9a4f534771a358f8b196a58272f	bcab1083e97f15a6e72c8b219ae3c488d8b2ea195149f6eb997a438de9da0943	ALTA
123	2026-06-11 22:27:47.434873-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	6	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T22:27:47.434873-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	47104b326600deac667ae73c27e12a1f612417c01021df3e4a4b57b92f4ef59e	4eea10aff73845859b084b79123f3918d04accbb79154a0f930bd0da44a989e7	ALTA
1	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	usuarios	INSERT	d59131e8-889f-4620-a173-69299bf7ce0e	\N	{"activo": true, "id_rol": 1, "username": "admin", "email_enc": "\\\\xc30d04090302c1ee5635f12bb3e46ed24a016fa9eb3585f5a435d9ad951dc58dcb73462a3a464366094536ebd4ecb312822439eb46223398319cff204442fc6dc95ffc68e9d2ad60f0088bb24b274aa51e253734e4448c0135198d", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": null, "telefono_enc": "\\\\xc30d040903026ea02ab7a295bccf66d23a01fd77e93789521bbb3c854038fd0e0ac89e7d94c8e3c82752617e14e68d10a3394af049b4a9b300882306249001ffa5f424d680ae00ee3f9d82", "last_login_at": null, "password_hash": "$2a$12$4SUB5veHwHnagbLgWbYjLua/uHM9PBPVXutBkFFiHN7ZQ6bD/LobW", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0}	::1	\N	\N	8f5b0555b970673d900b40129d65fd54e02c4447cbc8c7de8adf2b3ba004bc23	NORMAL
2	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	usuarios	INSERT	220bcdac-89f8-4e8b-b911-75f9bbabe9ff	\N	{"activo": true, "id_rol": 2, "username": "gerente", "email_enc": "\\\\xc30d04090302ecc868bcbfd30c9461d24d0156a1b492903b98a2f79ebb5c525bd1f93300b35b52fced351a1be00cc8ab990af8c7b4f233e7108a9fe70d328c5a726cc0850473e1514f97601632328f33bfb78a48769aee74cad4095e1a0a", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "220bcdac-89f8-4e8b-b911-75f9bbabe9ff", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": null, "telefono_enc": "\\\\xc30d04090302ca0b727234c4c03575d23a017625c8292e8a480732c58e9b70946a5e6377de04a74f6eec23a9200d85f41c29b6c4661a3a2faf2aba24c9adc255128a496b30d4b34b25abda", "last_login_at": null, "password_hash": "$2a$12$sIpLd65XAT.7rj3aiJ2PD.kQL5StUTdNG6dyQPYKWO0TodvTap606", "bloqueado_hasta": null, "nombre_completo": "Gerente General Supermarket", "intentos_fallidos": 0}	::1	\N	8f5b0555b970673d900b40129d65fd54e02c4447cbc8c7de8adf2b3ba004bc23	802fc98c05dc22a680f959865abc2ee52037b292932ad8535b29e14a345d3d11	NORMAL
3	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	usuarios	INSERT	8288ec0e-3c6d-43ba-8bee-765a8419883e	\N	{"activo": true, "id_rol": 3, "username": "auditor", "email_enc": "\\\\xc30d04090302cb2730865ecdf0bf7bd24e01a42c71c8004e3507c552a84af7ab60c55d6fc6525864ac93e80f80d2e9dad2b133bf781f9a62da95523b837cc92837c2b73998a1b40a43dc535b97212fbf803d7275f411fe1f7ea49fe27c00c0", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8288ec0e-3c6d-43ba-8bee-765a8419883e", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": null, "telefono_enc": "\\\\xc30d0409030212e0135ae78eef0677d23a01a5184e2635c64481289a5591130185d3e4b8d8cc7d9d3a50a35ac01869e51e3739d9ebd2d377ec1d102c3710ddf2f885e35d44584d10965df9", "last_login_at": null, "password_hash": "$2a$12$1qy2GW/FkhOSN8Pt4qAOJOUndXFsyN8wQOrn08Gs/9bC4E1W2KLoC", "bloqueado_hasta": null, "nombre_completo": "Auditor de Seguridad Supermarket", "intentos_fallidos": 0}	::1	\N	802fc98c05dc22a680f959865abc2ee52037b292932ad8535b29e14a345d3d11	72b7f6709433dd918bd3de99ef7c5cb18841a4e0789639362d5c9f7a054e0183	NORMAL
4	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	usuarios	INSERT	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	\N	{"activo": true, "id_rol": 4, "username": "cajero_centro", "email_enc": "\\\\xc30d04090302ebb31c3a6c09ac1a70d25201f3753318d60e7e382d8c7201dfd263728232888196e25a9c4a82dc49ff7f90d99c37b1959bbdf3c9594e93c99a1483466b0eb77f0ce5336f927c9f1e6894814ea6046c8d739bb016a3ebe86c5c156be477", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": 1, "telefono_enc": "\\\\xc30d04090302880f82fee1325b0069d23a01e30cee65dbefc9ac5405b771ea94d87937b4745a68aadcd5fb48156d0f5c78d897d845a899e16cfb0f9bf2c4adc24f929cde948de65a073574", "last_login_at": null, "password_hash": "$2a$12$xseD175r48xCQz4pYTwZBeo4QMhY3LUU9rov10NDra.zvpcr1XW4a", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0}	::1	\N	72b7f6709433dd918bd3de99ef7c5cb18841a4e0789639362d5c9f7a054e0183	adf1f03bb38b6340c0e54f09c92df54a32c016df179e28852372b39b0ace319d	NORMAL
5	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	usuarios	INSERT	8bb51c66-7b65-4b6e-8412-e548133f3e4a	\N	{"activo": true, "id_rol": 4, "username": "cajero_sur", "email_enc": "\\\\xc30d040903027aa32dc4924c8cd06dd24f01abf3f06416d4824997469dd1cbb05eb8cf69daeae1a8283d8dba3d87a100579c5916142e9c16545de658b903794ec75c178460f4dc2800a5b7144348b681dfa0a4cd5db548937ddb10ba1dd2c74c", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": 2, "telefono_enc": "\\\\xc30d040903022908303c29d729c57ed23a01d51f3bbf1aecc8ab7efad7d549deef5c9066a6c16a98c04bf2bab7bf8ab8ce828b47b0831a385736f74c169bfe1747d0875241eb6f62e74f53", "last_login_at": null, "password_hash": "$2a$12$BHG3JLXFy1v8xMqEDiK6W.yIw..SMBzcRLaeVgapEgFex0Y2U9Vp.", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0}	::1	\N	adf1f03bb38b6340c0e54f09c92df54a32c016df179e28852372b39b0ace319d	d64d780f35fb4bc7f841a7f300ac58f6bb73ab8694db949ae4e0029ce1201092	NORMAL
29	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	1	\N	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 1, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	104647c3933284ef8811e971635d48747f1b3373f6c0d9e794ac859c950bcf73	3f1271a1425af8cbabcd43d8b90469c12f3c6d3b4bae4b7f81e0a0e1c4794ef5	NORMAL
6	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	usuarios	INSERT	9f5f2051-1a46-4431-99aa-c3b44ec53811	\N	{"activo": true, "id_rol": 4, "username": "cajero_elalto", "email_enc": "\\\\xc30d04090302bd2a56c02f1d14917dd252013432a78dffc130bc73153bfb89c65a1e6b91659fa7c7a87aa876d532aebdf91506decee04f973318454614b446fb45a0fa77512fdb90c9122b668797080f9439b6ccb6738a832a6b90918e528b2f318deb", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "9f5f2051-1a46-4431-99aa-c3b44ec53811", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": 3, "telefono_enc": "\\\\xc30d04090302915eaea1f86327a972d23a01c906d6110b291fed5e1e34535f3e33a4202774604866f896e12dfa74cb4173bbb4a90344c673ed477d9bf579dcef8754564dd34ac8fefe8963", "last_login_at": null, "password_hash": "$2a$12$XxAp4aD27CuVYqn7uai2VOU5TwjumQf6.73Ifd5muphOC90xs2/EW", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal El Alto", "intentos_fallidos": 0}	::1	\N	d64d780f35fb4bc7f841a7f300ac58f6bb73ab8694db949ae4e0029ce1201092	bcd913c7d7883c2ea493fc229b3ad23e543c5675f5a4c714da19a1f2a4ad86bb	NORMAL
7	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	usuarios	INSERT	9a733efa-12a0-4f43-a560-aebf811dc11a	\N	{"activo": true, "id_rol": 5, "username": "almacen_centro", "email_enc": "\\\\xc30d04090302a43577cba41855136dd251013b1580dddef5f7df1badd2a0c821ae306a7a6d7fe22585fc96d56533f1d9b08d04b4523ed119e5582b21a7be13e54fc5b368b0e3e608df20646df59ad2e84263b14bd1a38372f656821e374c43246b9f", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "9a733efa-12a0-4f43-a560-aebf811dc11a", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": 1, "telefono_enc": "\\\\xc30d040903027f08f52fd4186c3e70d23a01ab9ca1815f68000aa93b467a523e6b14ba4fb99588a1fb5ad2bfbee7c3cfc98c3edb05a307de565dacb0b2ee63d5a7d5e0a3bf0d860d5008ae", "last_login_at": null, "password_hash": "$2a$12$DaBnqhD2FDDhceohU2vDHOXhSdNFVIWYxULk5IS3KSltDf6j.ZGUi", "bloqueado_hasta": null, "nombre_completo": "Encargado de Almacén Centro", "intentos_fallidos": 0}	::1	\N	bcd913c7d7883c2ea493fc229b3ad23e543c5675f5a4c714da19a1f2a4ad86bb	4e7ebdbc2282664c413a2b41584516e387193d994907f3c3b12b25407424eade	NORMAL
8	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	usuarios	INSERT	19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	\N	{"activo": true, "id_rol": 6, "username": "ia_bot", "email_enc": "\\\\xc30d040903022ecd09fc7f005f4876d24701455c7e7604e19149b6a8637bd7ef266da32685b9f99fae9f8d65b7a878ab551426f2d4c4f9a9756561340debee624d6132cf37660dadd403f898696af5f70b5f3a669de6ccd0", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": null, "telefono_enc": "\\\\xc30d0409030238bef8bd63d8fa9275d23a01b15414eebfe0dd49b72dc16308b2f21c98791ae233fe4a7710be08ca619eb5a8e9e15e38bccefeb2b51557613061350a8ce1f80bd02f19f7df", "last_login_at": null, "password_hash": "$2a$12$gd.w9JeH1BxQ0H.gc7/1fO1NcPFsaRVuikkfF4gc2YBLIAi64QDl.", "bloqueado_hasta": null, "nombre_completo": "Motor IA de Supermarket", "intentos_fallidos": 0}	::1	\N	4e7ebdbc2282664c413a2b41584516e387193d994907f3c3b12b25407424eade	09e4c1157c2ee040d465b26c96054ee2109efef1fe82f41f33657e96a9334e78	NORMAL
9	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	1	\N	{"activo": true, "nombre": "Arroz Grano de Oro 1kg", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Arroz seleccionado bolsa 1kg", "id_producto": 1, "codigo_barra": "775000000001", "id_categoria": 1, "id_proveedor": 1, "precio_venta": 8.50, "precio_compra": 6.50, "unidad_medida": "bolsa"}	::1	\N	09e4c1157c2ee040d465b26c96054ee2109efef1fe82f41f33657e96a9334e78	81b66d0c9e6f1a4f61c7d5209c22b358e40a886ea33df7f620165897393c4321	NORMAL
10	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	2	\N	{"activo": true, "nombre": "Azúcar Blanca 1kg", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Azúcar blanca refinada", "id_producto": 2, "codigo_barra": "775000000002", "id_categoria": 1, "id_proveedor": 1, "precio_venta": 7.50, "precio_compra": 5.80, "unidad_medida": "bolsa"}	::1	\N	81b66d0c9e6f1a4f61c7d5209c22b358e40a886ea33df7f620165897393c4321	b0c790ccf83d8a14e46c2041a7a7eeca776581729155991d18cbe79e13a8910c	NORMAL
11	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	3	\N	{"activo": true, "nombre": "Fideo Cortado 400g", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Fideo familiar paquete 400g", "id_producto": 3, "codigo_barra": "775000000003", "id_categoria": 1, "id_proveedor": 1, "precio_venta": 4.80, "precio_compra": 3.20, "unidad_medida": "paquete"}	::1	\N	b0c790ccf83d8a14e46c2041a7a7eeca776581729155991d18cbe79e13a8910c	198fc356ea3f976fcd592a74a994347ae6c6c7ab08546f4447208c6bba3f1f6f	NORMAL
12	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	4	\N	{"activo": true, "nombre": "Aceite Vegetal 900ml", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Aceite vegetal botella 900ml", "id_producto": 4, "codigo_barra": "775000000004", "id_categoria": 1, "id_proveedor": 1, "precio_venta": 12.50, "precio_compra": 9.00, "unidad_medida": "botella"}	::1	\N	198fc356ea3f976fcd592a74a994347ae6c6c7ab08546f4447208c6bba3f1f6f	92edd0c8878037644a183a0533a9e3ebec020ed135c3638f5f90d06edd279ac3	NORMAL
13	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	5	\N	{"activo": true, "nombre": "Leche Entera 1L", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Leche entera larga vida", "id_producto": 5, "codigo_barra": "775000000005", "id_categoria": 2, "id_proveedor": 2, "precio_venta": 7.00, "precio_compra": 5.00, "unidad_medida": "unidad"}	::1	\N	92edd0c8878037644a183a0533a9e3ebec020ed135c3638f5f90d06edd279ac3	361fc263453bd6eb6bbca4fe9fc94d4894370ab2fecb37cb6e6be2ca1abe32aa	NORMAL
14	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	6	\N	{"activo": true, "nombre": "Yogurt Frutilla 1L", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Yogurt sabor frutilla", "id_producto": 6, "codigo_barra": "775000000006", "id_categoria": 2, "id_proveedor": 2, "precio_venta": 10.00, "precio_compra": 7.50, "unidad_medida": "unidad"}	::1	\N	361fc263453bd6eb6bbca4fe9fc94d4894370ab2fecb37cb6e6be2ca1abe32aa	cf48c79fecea668711852a15690cc8ccbdde5b33dde1bc7ef8c357b353b12a05	NORMAL
15	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	7	\N	{"activo": true, "nombre": "Queso Fresco 500g", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Queso fresco tradicional", "id_producto": 7, "codigo_barra": "775000000007", "id_categoria": 2, "id_proveedor": 2, "precio_venta": 24.00, "precio_compra": 18.00, "unidad_medida": "unidad"}	::1	\N	cf48c79fecea668711852a15690cc8ccbdde5b33dde1bc7ef8c357b353b12a05	1bbb448b0dbbed17a41ad7c410fbc6573e61b23ef9cbcad33bc5aa988a307981	NORMAL
17	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	9	\N	{"activo": true, "nombre": "Refresco Cola 2L", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Bebida gaseosa cola", "id_producto": 9, "codigo_barra": "775000000009", "id_categoria": 3, "id_proveedor": 3, "precio_venta": 10.50, "precio_compra": 7.00, "unidad_medida": "botella"}	::1	\N	a7254c580d911390856d4c92805084bbe8fb2b41071466a0b7cfe44101de6f39	411f680af0903d6435f3ad031e28269178b15e787fad542274392394a7aeccc2	NORMAL
18	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	10	\N	{"activo": true, "nombre": "Jugo Durazno 1L", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Jugo sabor durazno", "id_producto": 10, "codigo_barra": "775000000010", "id_categoria": 3, "id_proveedor": 3, "precio_venta": 8.00, "precio_compra": 5.50, "unidad_medida": "unidad"}	::1	\N	411f680af0903d6435f3ad031e28269178b15e787fad542274392394a7aeccc2	20428013dc24c1897f6577c269c38160a903ac201aa468eabc2a2a3a936fad2a	NORMAL
19	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	11	\N	{"activo": true, "nombre": "Detergente 1kg", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Detergente en polvo", "id_producto": 11, "codigo_barra": "775000000011", "id_categoria": 4, "id_proveedor": 4, "precio_venta": 16.00, "precio_compra": 11.00, "unidad_medida": "bolsa"}	::1	\N	20428013dc24c1897f6577c269c38160a903ac201aa468eabc2a2a3a936fad2a	cfad7e4b958e7f32f309290467715ff8b87f3153de4c475fbb80800464859477	NORMAL
20	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	12	\N	{"activo": true, "nombre": "Lavandina 1L", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Lavandina desinfectante", "id_producto": 12, "codigo_barra": "775000000012", "id_categoria": 4, "id_proveedor": 4, "precio_venta": 6.50, "precio_compra": 4.00, "unidad_medida": "botella"}	::1	\N	cfad7e4b958e7f32f309290467715ff8b87f3153de4c475fbb80800464859477	931dc70a7e77012690b61822f6668b37942f402e0247ac0f293d8c695b5b584f	NORMAL
21	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	13	\N	{"activo": true, "nombre": "Jabón Tocador", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Jabón de tocador familiar", "id_producto": 13, "codigo_barra": "775000000013", "id_categoria": 5, "id_proveedor": 4, "precio_venta": 4.00, "precio_compra": 2.50, "unidad_medida": "unidad"}	::1	\N	931dc70a7e77012690b61822f6668b37942f402e0247ac0f293d8c695b5b584f	6632ade30820ab9124894fe162fd351bc84cf29b62a4485a53c7ce35f70db338	NORMAL
22	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	14	\N	{"activo": true, "nombre": "Shampoo 400ml", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Shampoo familiar", "id_producto": 14, "codigo_barra": "775000000014", "id_categoria": 5, "id_proveedor": 4, "precio_venta": 20.00, "precio_compra": 13.00, "unidad_medida": "botella"}	::1	\N	6632ade30820ab9124894fe162fd351bc84cf29b62a4485a53c7ce35f70db338	1a0507bfc420d1cde9f46e94e5868c8a0b716da9007ab05d46d328573987b51c	NORMAL
23	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	15	\N	{"activo": true, "nombre": "Papel Higiénico x4", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Pack papel higiénico 4 unidades", "id_producto": 15, "codigo_barra": "775000000015", "id_categoria": 5, "id_proveedor": 4, "precio_venta": 18.00, "precio_compra": 12.00, "unidad_medida": "pack"}	::1	\N	1a0507bfc420d1cde9f46e94e5868c8a0b716da9007ab05d46d328573987b51c	7ddd45f375478a38a4b8cf4e1a4952c72bf20ba73a5bd8fbfd1dc6f46a52404f	NORMAL
24	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	16	\N	{"activo": true, "nombre": "Pollo por kg", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Pollo fresco por kilogramo", "id_producto": 16, "codigo_barra": "775000000016", "id_categoria": 6, "id_proveedor": 1, "precio_venta": 17.50, "precio_compra": 13.00, "unidad_medida": "kg"}	::1	\N	7ddd45f375478a38a4b8cf4e1a4952c72bf20ba73a5bd8fbfd1dc6f46a52404f	3a4498a412aed421b32721e05efce45eff22e1d2ce0a008ea037a626355fdc62	NORMAL
25	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	17	\N	{"activo": true, "nombre": "Salchicha 500g", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Salchicha familiar", "id_producto": 17, "codigo_barra": "775000000017", "id_categoria": 6, "id_proveedor": 1, "precio_venta": 18.00, "precio_compra": 12.00, "unidad_medida": "paquete"}	::1	\N	3a4498a412aed421b32721e05efce45eff22e1d2ce0a008ea037a626355fdc62	4d6012443f903d41ac2dd863be7e73cb37295e289040357d762827366e127835	NORMAL
26	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	18	\N	{"activo": true, "nombre": "Pan Marraqueta", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Pan marraqueta por unidad", "id_producto": 18, "codigo_barra": "775000000018", "id_categoria": 7, "id_proveedor": 1, "precio_venta": 0.70, "precio_compra": 0.35, "unidad_medida": "unidad"}	::1	\N	4d6012443f903d41ac2dd863be7e73cb37295e289040357d762827366e127835	31007ff3fc58f85c95ebaff79a51c9d10af73c893f6dd67aadc591cbb0496eb1	NORMAL
27	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	19	\N	{"activo": true, "nombre": "Galletas Vainilla", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Galletas dulces sabor vainilla", "id_producto": 19, "codigo_barra": "775000000019", "id_categoria": 7, "id_proveedor": 1, "precio_venta": 5.00, "precio_compra": 3.00, "unidad_medida": "paquete"}	::1	\N	31007ff3fc58f85c95ebaff79a51c9d10af73c893f6dd67aadc591cbb0496eb1	dcec3c7a67f1c0b50ffc446782e1552c3b6554081104b51d07527f52f39487e3	NORMAL
28	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	productos	INSERT	20	\N	{"activo": true, "nombre": "Café Instantáneo 170g", "created_at": "2026-06-11T11:51:06.85233-04:00", "updated_at": "2026-06-11T11:51:06.85233-04:00", "descripcion": "Café instantáneo frasco 170g", "id_producto": 20, "codigo_barra": "775000000020", "id_categoria": 1, "id_proveedor": 1, "precio_venta": 30.00, "precio_compra": 21.00, "unidad_medida": "frasco"}	::1	\N	dcec3c7a67f1c0b50ffc446782e1552c3b6554081104b51d07527f52f39487e3	104647c3933284ef8811e971635d48747f1b3373f6c0d9e794ac859c950bcf73	NORMAL
30	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	1	\N	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 1, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	3f1271a1425af8cbabcd43d8b90469c12f3c6d3b4bae4b7f81e0a0e1c4794ef5	685bfc900966aa2a50929c59449c221cb764665cd10d753e7e80af52227fff7f	NORMAL
31	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	1	\N	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 1, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	685bfc900966aa2a50929c59449c221cb764665cd10d753e7e80af52227fff7f	e736d5959f6faa367d1779eb6f0b0ef41e38dedfdac12ff1ccfd953ac0bccddb	NORMAL
32	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	2	\N	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 2, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e736d5959f6faa367d1779eb6f0b0ef41e38dedfdac12ff1ccfd953ac0bccddb	c349286c64e3fdc967b5c8994b64fbdf0b5b7407e7b5a44af4c1f5178fb8ac0a	NORMAL
33	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	2	\N	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 2, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	c349286c64e3fdc967b5c8994b64fbdf0b5b7407e7b5a44af4c1f5178fb8ac0a	a9ce8b62507830e70d3378fcf7a0f26329a93eb6e49e47da08e7b20f441fe55d	NORMAL
34	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	2	\N	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 2, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	a9ce8b62507830e70d3378fcf7a0f26329a93eb6e49e47da08e7b20f441fe55d	952d194ec5ab5b527e4c1b67b70dc6e04d5db4da9a452e58b219f8d51d6592d4	NORMAL
35	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	3	\N	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 3, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	952d194ec5ab5b527e4c1b67b70dc6e04d5db4da9a452e58b219f8d51d6592d4	82df72185f8ca7eca1cf9b2a067a7b366c55baee09227f705784ca9cef633f11	NORMAL
36	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	3	\N	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 3, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	82df72185f8ca7eca1cf9b2a067a7b366c55baee09227f705784ca9cef633f11	3a16dd0624cc0980f4732d47de4fec1eff73f2540551039e851bd126046268b7	NORMAL
37	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	3	\N	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 3, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	3a16dd0624cc0980f4732d47de4fec1eff73f2540551039e851bd126046268b7	08f432e38a72bcb0dae7ea8671b69f041e55cd9b16a033e6bba9e170805968cb	NORMAL
38	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	4	\N	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 4, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	08f432e38a72bcb0dae7ea8671b69f041e55cd9b16a033e6bba9e170805968cb	12a7b19e8d8d4f15cc4ba04be62910ff32518c4e6717b0510bb6d2bb46555c1c	NORMAL
39	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	4	\N	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 4, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	12a7b19e8d8d4f15cc4ba04be62910ff32518c4e6717b0510bb6d2bb46555c1c	e7d1a15d1558a216c9edbd16e116ef61fc305dc99805672660737f8fde2524c1	NORMAL
40	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	4	\N	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 4, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e7d1a15d1558a216c9edbd16e116ef61fc305dc99805672660737f8fde2524c1	9d848a6e417eef4daaf6e915a66c53ebfeced53318cdc7af446a6b170265e40c	NORMAL
41	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	5	\N	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 5, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	9d848a6e417eef4daaf6e915a66c53ebfeced53318cdc7af446a6b170265e40c	f8285e72d3c708f4b60e8f4c392b359508ce93691cb1e2a424b7c807ee958d93	NORMAL
42	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	5	\N	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 5, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	f8285e72d3c708f4b60e8f4c392b359508ce93691cb1e2a424b7c807ee958d93	36467874e0186f1bc9eb0420d9db0f8254be359ceb830c4837b870bb876f2611	NORMAL
43	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	5	\N	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 5, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	36467874e0186f1bc9eb0420d9db0f8254be359ceb830c4837b870bb876f2611	e028585a5bb3f148a9064ac6e87cdf9d962f5c698a15561f4bb8cbe83c0b6e35	NORMAL
44	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	6	\N	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e028585a5bb3f148a9064ac6e87cdf9d962f5c698a15561f4bb8cbe83c0b6e35	00be370da65eef50f8d55576e4d6c462f7c9e172c2aeb6661def2279c9918c24	NORMAL
45	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	6	\N	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 6, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	00be370da65eef50f8d55576e4d6c462f7c9e172c2aeb6661def2279c9918c24	a2de67e00b51736f69cf7fcac7a2e4eac2375bec8bae015d14ffaf48694d9661	NORMAL
46	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	6	\N	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 6, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	a2de67e00b51736f69cf7fcac7a2e4eac2375bec8bae015d14ffaf48694d9661	ac8e8bb1c4759885afc3a2176690aa05974536f4584e441d4b2751ec77fc0d2b	NORMAL
47	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	7	\N	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 7, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	ac8e8bb1c4759885afc3a2176690aa05974536f4584e441d4b2751ec77fc0d2b	a3576c462637cc1bcd38ffcb4977639ff2bbe083b0606c7a5b3913403706ac2b	NORMAL
48	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	7	\N	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 7, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	a3576c462637cc1bcd38ffcb4977639ff2bbe083b0606c7a5b3913403706ac2b	d073ee00490cc6c94380f118c551927a9a8ddfff80e5ff310fb371e33d06c6ac	NORMAL
49	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	7	\N	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 7, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	d073ee00490cc6c94380f118c551927a9a8ddfff80e5ff310fb371e33d06c6ac	e20ad476088655e5e0546d243fac429ed4f1d0c75787325f4021251bc8cc5005	NORMAL
50	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	8	\N	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 8, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e20ad476088655e5e0546d243fac429ed4f1d0c75787325f4021251bc8cc5005	caca32ccc9443ae4e97e4d406366457e751256a29b061fff313925930bace0b9	NORMAL
51	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	8	\N	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 8, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	caca32ccc9443ae4e97e4d406366457e751256a29b061fff313925930bace0b9	baf1379c863e8850b0db4b4837483a78c8694d158284e3957017d53d7942b597	NORMAL
52	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	8	\N	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 8, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	baf1379c863e8850b0db4b4837483a78c8694d158284e3957017d53d7942b597	1dcc0d3dc1e4d418361784d448f9d0520a37871513ee18cfb6be2bf322fc7f03	NORMAL
53	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	9	\N	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 9, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	1dcc0d3dc1e4d418361784d448f9d0520a37871513ee18cfb6be2bf322fc7f03	c3052006bf10b38a472f9a280bd35295b96e1e9fd4e4dbfe9a3e7b3b378ef53a	NORMAL
54	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	9	\N	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 9, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	c3052006bf10b38a472f9a280bd35295b96e1e9fd4e4dbfe9a3e7b3b378ef53a	b6343621e18f4bf4796b19158a63a00b8343c898795a0eb485aca129deae8e5e	NORMAL
55	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	9	\N	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 9, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	b6343621e18f4bf4796b19158a63a00b8343c898795a0eb485aca129deae8e5e	c02630958b3578dbb2b5c091d0964872f14aa9a801008c887845679517977e9b	NORMAL
56	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	10	\N	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 10, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	c02630958b3578dbb2b5c091d0964872f14aa9a801008c887845679517977e9b	86d90469ee0c2f49e2e34fdc2c3801a1028ec498c63b4a9a2aa15e9bb0ba42f7	NORMAL
57	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	10	\N	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 10, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	86d90469ee0c2f49e2e34fdc2c3801a1028ec498c63b4a9a2aa15e9bb0ba42f7	f25ad16a03d2d1f32d54d0ece8c182439b61216a637a0cba398a4bbdce98cfd9	NORMAL
58	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	10	\N	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 10, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	f25ad16a03d2d1f32d54d0ece8c182439b61216a637a0cba398a4bbdce98cfd9	fe08c68560d1c82b6bdff994cf7325dc2f0a093cf5d080b5863ae5640b36279d	NORMAL
59	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	11	\N	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	fe08c68560d1c82b6bdff994cf7325dc2f0a093cf5d080b5863ae5640b36279d	199cda61b779cfcf1410b5616def0a2a68c37b6f95789e54700c88ca144554fc	NORMAL
60	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	11	\N	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 11, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	199cda61b779cfcf1410b5616def0a2a68c37b6f95789e54700c88ca144554fc	532e027e285a1a44f5d1606dd8cc8e2c5c3f11a9731a8555f403ba37811376e7	NORMAL
61	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	11	\N	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 11, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	532e027e285a1a44f5d1606dd8cc8e2c5c3f11a9731a8555f403ba37811376e7	e36d20cb265d0e86ba20dfec97b4e74070de3e97f00a3d2256307d05787db58a	NORMAL
62	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	12	\N	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e36d20cb265d0e86ba20dfec97b4e74070de3e97f00a3d2256307d05787db58a	ba003f4c19a089102a4c7e6a1ec13eaa21c078d3537cf7e0884031bf16b22248	NORMAL
63	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	12	\N	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 12, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	ba003f4c19a089102a4c7e6a1ec13eaa21c078d3537cf7e0884031bf16b22248	eae1625a2c45f8aa3d0f6a7a644e31e962322bc0dece5bb3bebfbba8af09b362	NORMAL
64	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	12	\N	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 12, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	eae1625a2c45f8aa3d0f6a7a644e31e962322bc0dece5bb3bebfbba8af09b362	66cdaaad122d8150265aaad90a3b08d2d9130c39d8b0b33be579f17fbb81d5e2	NORMAL
65	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	13	\N	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 13, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	66cdaaad122d8150265aaad90a3b08d2d9130c39d8b0b33be579f17fbb81d5e2	55098059862218ee6314bfa676b5f6f007f7f7610e79f18f5fa98663337b4b0c	NORMAL
66	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	13	\N	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 13, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	55098059862218ee6314bfa676b5f6f007f7f7610e79f18f5fa98663337b4b0c	d795de2eb5693d7df260c16212a132e83bc7a2bb953b47ec84922b3d83a83efc	NORMAL
67	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	13	\N	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 13, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	d795de2eb5693d7df260c16212a132e83bc7a2bb953b47ec84922b3d83a83efc	dc984e7e5934f970c32bc9516f381c7ad0ff38bd8d9ba88ca60703527f5bfe32	NORMAL
68	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	14	\N	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 14, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	dc984e7e5934f970c32bc9516f381c7ad0ff38bd8d9ba88ca60703527f5bfe32	8aa349ed85f8176b63b416e1de812376e65ef7ea56fbad0819e7b799365f10c2	NORMAL
69	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	14	\N	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 14, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	8aa349ed85f8176b63b416e1de812376e65ef7ea56fbad0819e7b799365f10c2	d6d5ec2f42641cef8638538e33bd66133b5e8b9c023cb0590428a8bf1a40551b	NORMAL
70	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	14	\N	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 14, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	d6d5ec2f42641cef8638538e33bd66133b5e8b9c023cb0590428a8bf1a40551b	68d2df7175bc303190c1f6f68e8b3fef46621328ef7da4451ad265bbdfc29ba1	NORMAL
71	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	15	\N	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 15, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	68d2df7175bc303190c1f6f68e8b3fef46621328ef7da4451ad265bbdfc29ba1	1a2d0e7b877a176770be8c48e7b09b2a59f97e1d67f9a8539cb05258b5df6c23	NORMAL
72	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	15	\N	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 15, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	1a2d0e7b877a176770be8c48e7b09b2a59f97e1d67f9a8539cb05258b5df6c23	f1977e9e69c2cc5b79b1cb7eef17e059b61be326395fc13b411c83e8eab7f8ac	NORMAL
73	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	15	\N	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 15, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	f1977e9e69c2cc5b79b1cb7eef17e059b61be326395fc13b411c83e8eab7f8ac	be24c2e367904c6b9539b3b357ba7b1f40833b35ab6a6d3aa254ce55d41e1b67	NORMAL
74	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	16	\N	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	be24c2e367904c6b9539b3b357ba7b1f40833b35ab6a6d3aa254ce55d41e1b67	cd0b2aa24639110dba502e18115411fd8ae42ab64c702281bdcdc7d5786e9693	NORMAL
75	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	16	\N	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 16, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	cd0b2aa24639110dba502e18115411fd8ae42ab64c702281bdcdc7d5786e9693	139ef341442d6191e6f83b3045b8985432385656f932246907fab33e56dcfb1e	NORMAL
76	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	16	\N	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 16, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	139ef341442d6191e6f83b3045b8985432385656f932246907fab33e56dcfb1e	4cad712308d7d4d2bef7b830ec3474004bb18ae794d0607e238b7b64e28d2627	NORMAL
77	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	17	\N	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 17, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	4cad712308d7d4d2bef7b830ec3474004bb18ae794d0607e238b7b64e28d2627	e61b0c921314f5970e0e8827be1b7c4a1daf50349f3c93642d8fb37b88c42659	NORMAL
78	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	17	\N	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 17, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e61b0c921314f5970e0e8827be1b7c4a1daf50349f3c93642d8fb37b88c42659	49f358703df13a18441d99431e60e0ba6a9ef28c82d3f8b2eb99ff52a2eee1ac	NORMAL
79	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	17	\N	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 17, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	49f358703df13a18441d99431e60e0ba6a9ef28c82d3f8b2eb99ff52a2eee1ac	34944c004c04f37035d6ef1a2e4da789e2868c787203ac6cd7a8bb2e685e7e85	NORMAL
80	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	18	\N	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 18, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	34944c004c04f37035d6ef1a2e4da789e2868c787203ac6cd7a8bb2e685e7e85	fb96cb472fb6fbb2a42d358567e82c7fba026b12214cedc0d52a0906d688d99e	NORMAL
81	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	18	\N	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 18, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	fb96cb472fb6fbb2a42d358567e82c7fba026b12214cedc0d52a0906d688d99e	1fd9e4266fd051fc53349599c3154abbe0de258cd51d2f7cfcb659689b25c7f7	NORMAL
82	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	18	\N	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 18, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	1fd9e4266fd051fc53349599c3154abbe0de258cd51d2f7cfcb659689b25c7f7	99903a121f32b79da97f2868a696243982733ba0c55e323bfad273dd9e04d27f	NORMAL
83	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	19	\N	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	99903a121f32b79da97f2868a696243982733ba0c55e323bfad273dd9e04d27f	fcf2520f1afa9693da97ebe6fca85b3e407dd1d8fe6f3428cad8ba3d5bff1f7e	NORMAL
84	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	19	\N	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 19, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	fcf2520f1afa9693da97ebe6fca85b3e407dd1d8fe6f3428cad8ba3d5bff1f7e	71f5e9fc390275a2f0bb182b310cbb2a856f79968ee620ac5d8bfe6fc44c23bf	NORMAL
85	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	19	\N	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 19, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	71f5e9fc390275a2f0bb182b310cbb2a856f79968ee620ac5d8bfe6fc44c23bf	65b79616e1077ddc492fbcacaa9986c764f6595f1c028700f4dadeaba9018660	NORMAL
86	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	20	\N	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 20, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	65b79616e1077ddc492fbcacaa9986c764f6595f1c028700f4dadeaba9018660	e0071cd5479006ad263ab9fd19ea08a4fea1539c512d504a8b6a082097199dc5	NORMAL
87	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	20	\N	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 20, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e0071cd5479006ad263ab9fd19ea08a4fea1539c512d504a8b6a082097199dc5	b5d739f91d11afe77116df274c3b1553dc5865ae463071443ed30dc5cd0358f7	NORMAL
88	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	inventario	INSERT	20	\N	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 20, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	b5d739f91d11afe77116df274c3b1553dc5865ae463071443ed30dc5cd0358f7	28e07078ac29a128ad70bc5abeee6387f7ca170b036be9d874ec5aa992ea23dc	NORMAL
89	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	clientes	INSERT	c4e9d394-ef5b-425c-b374-f093e6978fc2	\N	{"activo": true, "ci_enc": "\\\\xc30d04090302ea8765a8b0809ebe75d23d01770116119e70ac551ac0440f7a8ad6036c2b86060ad1dd49144984c35748ccfe2c3c8335499a945df672547cbe88e2030348c4663168d769b98af7a5", "nombres": "Juan", "apellidos": "Pérez Mamani", "email_enc": "\\\\xc30d040903024114287f41d6b2d565d24901752b7ca577ddd115085bb6253c396e24a50637f1ae37074b76393b66df47b9a8de558a9a2405fa6e17f33d20fbc09ae3d50db4e203b3d5e2dd24d4fff72c788b7559090b0cef10a5", "creado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_cliente": "c4e9d394-ef5b-425c-b374-f093e6978fc2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "telefono_enc": "\\\\xc30d0409030283becd1620e99b8463d23e01fa11a823d08eb9f9fb8899881f966c417df320952ceb6e01be3d67e434c4057f7bb66f1624b7fef952dd80daf3ef1aa46e3393a89851785a717c4b4695", "id_sucursal_registro": 1}	::1	\N	28e07078ac29a128ad70bc5abeee6387f7ca170b036be9d874ec5aa992ea23dc	38a892558facac14348ffe38c417bb76b6830a68ba8cc96e245eecbd98e2d78d	NORMAL
90	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	clientes	INSERT	5564f423-9f37-40b8-9a3e-23b666c1a35a	\N	{"activo": true, "ci_enc": "\\\\xc30d04090302e7711f1590af917377d23d01a9853ce676804064e0414842598f709b57a0c764c6f33ea9cdfcc6dda2404ba0ec11cacfc36683e793b9d2fb8a6677c8452d00de2e14892a49373ca8", "nombres": "María", "apellidos": "Quispe Flores", "email_enc": "\\\\xc30d04090302732298fb0ec264dc68d24b017702f50a0bf1fe8dbb35df74e00c13fd8d0d85a4f5712882e80bff6e58b25ef753eb6ac7d53175a3aa8949e48d9dc8ca59ff49429e59055add838baa6b90efb3a74aeea18181138a2966", "creado_por": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_cliente": "5564f423-9f37-40b8-9a3e-23b666c1a35a", "updated_at": "2026-06-11T11:51:06.85233-04:00", "telefono_enc": "\\\\xc30d04090302d3769095286ade8a69d23e01b31643fa6e96a41e7ece6e310feb27f58a2427054d560acf645f50e6ab2184dc01e7115f99bccfff1400d8789d9b146f2cb63153346dbfd1bcb3671315", "id_sucursal_registro": 2}	::1	\N	38a892558facac14348ffe38c417bb76b6830a68ba8cc96e245eecbd98e2d78d	5c67854b0f6376935f02a9c272390e41ea36c6323fc9164cec84ee9b1ffaa827	NORMAL
91	2026-06-11 11:51:06.85233-04	postgres	\N	ANONIMO	\N	app	clientes	INSERT	6dc731f6-4a52-4e31-a938-a57f0862f872	\N	{"activo": true, "ci_enc": "\\\\xc30d04090302d5af870ef57f40ec7cd23d01772a51701f96d6547f5b4265ccf0eb4d42d00f71792d5d384a0aca5d712c8e8393152e5fb60614985999aaf37253f391a79e7b910e3c96ed70725494", "nombres": "Carlos", "apellidos": "Choque Apaza", "email_enc": "\\\\xc30d040903021b956be36eec6af363d24c014ca1108549b50737d84581634d60e9411d4b428804ad3713eed3783b1d8843abc8855f29e039b655ae648768a606b9e2e635be2d01c2d29e86268eaf29b8fcaca1e4a500f5bc86271b181e", "creado_por": "9f5f2051-1a46-4431-99aa-c3b44ec53811", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_cliente": "6dc731f6-4a52-4e31-a938-a57f0862f872", "updated_at": "2026-06-11T11:51:06.85233-04:00", "telefono_enc": "\\\\xc30d040903023a7f0cb837ece95561d23e01ae2f3186d16276876c057f76d6c81cf5337c4f365ec6c77c37a87eddfc7a78b91fc9206011126fedfb1e1b093a1b5b0e474b46d9cf9c80d38b24e22320", "id_sucursal_registro": 3}	::1	\N	5c67854b0f6376935f02a9c272390e41ea36c6323fc9164cec84ee9b1ffaa827	32cf9b26a5a6c2af83113e7df3573a1234dead5ae82082cc1645c47da74e6a7f	NORMAL
124	2026-06-11 22:27:47.434873-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	6	\N	{"tipo": "VENTA", "fecha": "2026-06-11T22:27:47.434873-04:00", "cantidad": 1.00, "referencia": "38c4d97c-7b44-4109-8f55-0d3760d8c989", "descripcion": "Salida automática por venta", "id_producto": 6, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 4, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	4eea10aff73845859b084b79123f3918d04accbb79154a0f930bd0da44a989e7	f4e824b95f6b788a054697a9f2f54511e1b5712c420a40ac67c0a7d4b8c0b0c6	ALTA
132	2026-06-12 00:15:04.478586-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	0c18bf8e-324c-4596-afc8-92dc450cbd44	{"fecha": "2026-06-12T00:15:04.478586-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "0c18bf8e-324c-4596-afc8-92dc450cbd44", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:15:04.478586-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:15:04.478586-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T00:15:04.478586-04:00", "total": 52.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "0c18bf8e-324c-4596-afc8-92dc450cbd44", "impuesto": 6.83, "subtotal": 52.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:15:04.478586-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:15:04.478586-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	a4046d427eeeb8e107b9efd25ff5461c0130acb2a2d20fc7d5f1b66ac279d2ab	0b4dc96a92e09766d6aeacac57b9d6ddcbbc740471023f141cb321718a5e3d49	ALTA
135	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	2	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T22:27:47.434873-04:00", "id_producto": 2, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_producto": 2, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	b784cbafae62ab3d70c59488907967670932a89377e47df2d6df75a2206b7ae7	64768020be449690b43d085310bcefe1fc8fc74de14adf4ea74f3d04704f3959	ALTA
136	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	2	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:15:23.356919-04:00", "cantidad": 2.00, "referencia": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "descripcion": "Salida automática por venta", "id_producto": 2, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 6, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	64768020be449690b43d085310bcefe1fc8fc74de14adf4ea74f3d04704f3959	a7fe074a9c16a33e94c9264b01d1361d4032f35c89823082929f5c2a34ee5a93	ALTA
137	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	\N	{"cantidad": 1.00, "id_venta": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "subtotal": 17.50, "created_at": "2026-06-12T00:15:23.356919-04:00", "id_detalle": 7, "id_producto": 16, "precio_unitario": 17.50}	::1	\N	a7fe074a9c16a33e94c9264b01d1361d4032f35c89823082929f5c2a34ee5a93	76b1fba3f838049f9f5e20820c0175c11ca1b7c6b4ab1f4b53df71d3be1d8b25	NORMAL
138	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	16	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:15:04.478586-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	76b1fba3f838049f9f5e20820c0175c11ca1b7c6b4ab1f4b53df71d3be1d8b25	0315740b7f42db95fb16bbc17a790ab8f79e8f1cf2c4d6fa73cb734d870f9512	ALTA
139	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	16	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:15:23.356919-04:00", "cantidad": 1.00, "referencia": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "descripcion": "Salida automática por venta", "id_producto": 16, "id_sucursal": 1, "stock_nuevo": 76.00, "id_movimiento": 7, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 77.00}	::1	\N	0315740b7f42db95fb16bbc17a790ab8f79e8f1cf2c4d6fa73cb734d870f9512	6c5a6296e3368c1027725e3a0cb925507641cab4108094c665ff971a1af32dd5	ALTA
140	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	\N	{"cantidad": 1.00, "id_venta": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "subtotal": 10.50, "created_at": "2026-06-12T00:15:23.356919-04:00", "id_detalle": 8, "id_producto": 9, "precio_unitario": 10.50}	::1	\N	6c5a6296e3368c1027725e3a0cb925507641cab4108094c665ff971a1af32dd5	192e21b9a2e85b53b81d8cf4757201aa260be20dded2a0e8fc7ceb210cdbbfd6	NORMAL
141	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	9	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 9, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_producto": 9, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	192e21b9a2e85b53b81d8cf4757201aa260be20dded2a0e8fc7ceb210cdbbfd6	fdfb9fac1a31844f91e23b657d0e838c7d73b03577a5cfea0bffa7d2c763d501	ALTA
142	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	9	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:15:23.356919-04:00", "cantidad": 1.00, "referencia": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "descripcion": "Salida automática por venta", "id_producto": 9, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 8, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	fdfb9fac1a31844f91e23b657d0e838c7d73b03577a5cfea0bffa7d2c763d501	12a7c7c4b57780e389781939f053d211cfd2c2bb4a6349ce4f88a185ffdfc1f8	ALTA
143	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	\N	{"cantidad": 1.00, "id_venta": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "subtotal": 8.00, "created_at": "2026-06-12T00:15:23.356919-04:00", "id_detalle": 9, "id_producto": 10, "precio_unitario": 8.00}	::1	\N	12a7c7c4b57780e389781939f053d211cfd2c2bb4a6349ce4f88a185ffdfc1f8	214f897f9f259b6aef493c69d6f1657b0548d10e630caf6a0df0755d2814df33	NORMAL
144	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	10	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 10, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_producto": 10, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	214f897f9f259b6aef493c69d6f1657b0548d10e630caf6a0df0755d2814df33	0f97f77fd901901c53f776d9e1118da0ff2db5b91fa0932124946189096cc036	ALTA
145	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	10	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:15:23.356919-04:00", "cantidad": 1.00, "referencia": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "descripcion": "Salida automática por venta", "id_producto": 10, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 9, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	0f97f77fd901901c53f776d9e1118da0ff2db5b91fa0932124946189096cc036	082299d6570c93516af54be193f0b7d97320596f25cff4c683cc9e69e9e9534e	ALTA
157	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	277991f7-2ca7-43e7-856f-a411f5d45d0e	\N	{"cantidad": 1.00, "id_venta": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "subtotal": 10.00, "created_at": "2026-06-12T00:17:16.78786-04:00", "id_detalle": 13, "id_producto": 6, "precio_unitario": 10.00}	::1	\N	66c1dba208e4925801093e2ca62975d8997a029eb601a48ff693c6b5b77f080c	506914f51dc1bd5e4b51115bbbc259574cc6b741ab595552c1c978f9b7d8dc2c	NORMAL
146	2026-06-12 00:15:23.356919-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	e1208685-6ea5-4f9a-8fe0-6bb27d67616e	{"fecha": "2026-06-12T00:15:23.356919-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:15:23.356919-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T00:15:23.356919-04:00", "total": 51.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "e1208685-6ea5-4f9a-8fe0-6bb27d67616e", "impuesto": 6.63, "subtotal": 51.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:15:23.356919-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	082299d6570c93516af54be193f0b7d97320596f25cff4c683cc9e69e9e9534e	bb8196000aee68e1b9d7b9d8507f2617aa572a9085143424b39bf8d619f053c2	ALTA
147	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	277991f7-2ca7-43e7-856f-a411f5d45d0e	\N	{"fecha": "2026-06-12T00:17:16.78786-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:17:16.78786-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	bb8196000aee68e1b9d7b9d8507f2617aa572a9085143424b39bf8d619f053c2	912248cf7c8ec87b527edd9f368eb18a7838f9cd4d0292687f4d5d32f2c2069f	ALTA
148	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	277991f7-2ca7-43e7-856f-a411f5d45d0e	\N	{"cantidad": 1.00, "id_venta": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "subtotal": 6.50, "created_at": "2026-06-12T00:17:16.78786-04:00", "id_detalle": 10, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	912248cf7c8ec87b527edd9f368eb18a7838f9cd4d0292687f4d5d32f2c2069f	83c36e96892e9a0813702dabb8e8d0a8f4277180c384ba62f5ecd17037fc3a0a	NORMAL
149	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	83c36e96892e9a0813702dabb8e8d0a8f4277180c384ba62f5ecd17037fc3a0a	73df6d76d960fae53c09eb284ab6e7916c9e30425ac0ee9778391e6f13b895b8	ALTA
150	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:17:16.78786-04:00", "cantidad": 1.00, "referencia": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 10, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	73df6d76d960fae53c09eb284ab6e7916c9e30425ac0ee9778391e6f13b895b8	a56ae30f0c07ae0833e5f64110f2c29bb94b78a4ca97b427363165a5f7d22e9d	ALTA
151	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	277991f7-2ca7-43e7-856f-a411f5d45d0e	\N	{"cantidad": 1.00, "id_venta": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "subtotal": 20.00, "created_at": "2026-06-12T00:17:16.78786-04:00", "id_detalle": 11, "id_producto": 14, "precio_unitario": 20.00}	::1	\N	a56ae30f0c07ae0833e5f64110f2c29bb94b78a4ca97b427363165a5f7d22e9d	0e5d614fc3454e96bdd074b344e2b0c57ab923ee58c4b74e99c1fc4389d01f2d	NORMAL
152	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	14	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 14, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_producto": 14, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	0e5d614fc3454e96bdd074b344e2b0c57ab923ee58c4b74e99c1fc4389d01f2d	54a89bbf2f6516933fc1d1abeb1f0af3b6ac4045eacea0ea26ba96c22a0bec16	ALTA
153	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	14	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:17:16.78786-04:00", "cantidad": 1.00, "referencia": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "descripcion": "Salida automática por venta", "id_producto": 14, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 11, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	54a89bbf2f6516933fc1d1abeb1f0af3b6ac4045eacea0ea26ba96c22a0bec16	c0bb2d2389deccd4586a507e602740e08bf724506c6f2feaca5cc4b0467a54f4	ALTA
154	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	277991f7-2ca7-43e7-856f-a411f5d45d0e	\N	{"cantidad": 1.00, "id_venta": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "subtotal": 16.00, "created_at": "2026-06-12T00:17:16.78786-04:00", "id_detalle": 12, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	c0bb2d2389deccd4586a507e602740e08bf724506c6f2feaca5cc4b0467a54f4	830248266364ca33eea44147e99d75c1cac72d3d7864367d150b5da2be9e4096	NORMAL
155	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	830248266364ca33eea44147e99d75c1cac72d3d7864367d150b5da2be9e4096	d25cd0d080913835cb133b0396351d8ee5db72d0f40550c88d209414ae528bf2	ALTA
156	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:17:16.78786-04:00", "cantidad": 1.00, "referencia": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 12, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	d25cd0d080913835cb133b0396351d8ee5db72d0f40550c88d209414ae528bf2	66c1dba208e4925801093e2ca62975d8997a029eb601a48ff693c6b5b77f080c	ALTA
158	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	6	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T22:27:47.434873-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	506914f51dc1bd5e4b51115bbbc259574cc6b741ab595552c1c978f9b7d8dc2c	222e7e332c9fecd45b90dc3477a818d9f2ff870aef739de92e746615805be5cc	ALTA
159	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	6	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:17:16.78786-04:00", "cantidad": 1.00, "referencia": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "descripcion": "Salida automática por venta", "id_producto": 6, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 13, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	222e7e332c9fecd45b90dc3477a818d9f2ff870aef739de92e746615805be5cc	3fac3f9414269be3a47f1fb741d297092f8e3668308a85a0c83ecfe3b6d63949	ALTA
160	2026-06-12 00:17:16.78786-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	277991f7-2ca7-43e7-856f-a411f5d45d0e	{"fecha": "2026-06-12T00:17:16.78786-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:17:16.78786-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T00:17:16.78786-04:00", "total": 52.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "277991f7-2ca7-43e7-856f-a411f5d45d0e", "impuesto": 6.83, "subtotal": 52.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:17:16.78786-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	3fac3f9414269be3a47f1fb741d297092f8e3668308a85a0c83ecfe3b6d63949	1adbd77d78ef54743bef3af61608332635ddb1483d55b2758c1796fbc5c4f47e	ALTA
161	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	\N	{"fecha": "2026-06-12T00:20:39.015181-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:20:39.015181-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	1adbd77d78ef54743bef3af61608332635ddb1483d55b2758c1796fbc5c4f47e	c435a9a3c835ced578a8af3c84a61af8d352a95cb0d144868b0b9f6fd9bfc7ec	ALTA
162	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	\N	{"cantidad": 1.00, "id_venta": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "subtotal": 8.00, "created_at": "2026-06-12T00:20:39.015181-04:00", "id_detalle": 14, "id_producto": 10, "precio_unitario": 8.00}	::1	\N	c435a9a3c835ced578a8af3c84a61af8d352a95cb0d144868b0b9f6fd9bfc7ec	78517b85136c2339852ca2c7fb84a56e54b9cfbb9ed71303b7473db588878962	NORMAL
163	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	10	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_producto": 10, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_producto": 10, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	78517b85136c2339852ca2c7fb84a56e54b9cfbb9ed71303b7473db588878962	73f450ec62927c8acf3fa26747d33f17558bb7957cd7e8c1039cb9f12318188f	ALTA
164	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	10	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:20:39.015181-04:00", "cantidad": 1.00, "referencia": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "descripcion": "Salida automática por venta", "id_producto": 10, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 14, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	73f450ec62927c8acf3fa26747d33f17558bb7957cd7e8c1039cb9f12318188f	ceaae03ce6ab67bdf55dc00af84f0301c73f65846e66e83c3de71866da9919de	ALTA
165	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	\N	{"cantidad": 1.00, "id_venta": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "subtotal": 10.50, "created_at": "2026-06-12T00:20:39.015181-04:00", "id_detalle": 15, "id_producto": 9, "precio_unitario": 10.50}	::1	\N	ceaae03ce6ab67bdf55dc00af84f0301c73f65846e66e83c3de71866da9919de	5f54388421b6426f7b3559e9655445ed92911fb9cef1a699c56d148b8a0fbb0c	NORMAL
166	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	9	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_producto": 9, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_producto": 9, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	5f54388421b6426f7b3559e9655445ed92911fb9cef1a699c56d148b8a0fbb0c	c667cb2636f45a6d472e645570fde09f4a33979d549444d0739d1b5877ba7537	ALTA
167	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	9	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:20:39.015181-04:00", "cantidad": 1.00, "referencia": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "descripcion": "Salida automática por venta", "id_producto": 9, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 15, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	c667cb2636f45a6d472e645570fde09f4a33979d549444d0739d1b5877ba7537	5469bc4db4aff4021146566449172f08d6d1aa857a88d44c5c22781a033cb119	ALTA
168	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	\N	{"cantidad": 1.00, "id_venta": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "subtotal": 17.50, "created_at": "2026-06-12T00:20:39.015181-04:00", "id_detalle": 16, "id_producto": 16, "precio_unitario": 17.50}	::1	\N	5469bc4db4aff4021146566449172f08d6d1aa857a88d44c5c22781a033cb119	565adc7997844d54e0b17a1a12acacddc35a8f5d6764eb8421f624bd7a5075f8	NORMAL
169	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	16	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 75.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	565adc7997844d54e0b17a1a12acacddc35a8f5d6764eb8421f624bd7a5075f8	7de6a669f31623316245a6fb2ae623f286976592e3819803d90e7484c50f52b2	ALTA
170	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	16	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:20:39.015181-04:00", "cantidad": 1.00, "referencia": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "descripcion": "Salida automática por venta", "id_producto": 16, "id_sucursal": 1, "stock_nuevo": 75.00, "id_movimiento": 16, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 76.00}	::1	\N	7de6a669f31623316245a6fb2ae623f286976592e3819803d90e7484c50f52b2	2f62d29f0f3d1dd412b6baead770c7a0668f599f0422be37b1e06c6f670b934c	ALTA
171	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	\N	{"cantidad": 1.00, "id_venta": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "subtotal": 18.00, "created_at": "2026-06-12T00:20:39.015181-04:00", "id_detalle": 17, "id_producto": 17, "precio_unitario": 18.00}	::1	\N	2f62d29f0f3d1dd412b6baead770c7a0668f599f0422be37b1e06c6f670b934c	c48f588bb7b457373ec71c83991d9fdad5422e5742a0585b9bc1dc14c46fa2ba	NORMAL
172	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	17	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 17, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_producto": 17, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	c48f588bb7b457373ec71c83991d9fdad5422e5742a0585b9bc1dc14c46fa2ba	6736bbd007c6ea34d8846c81ff8c76eef0d63b618cddc30c5cc18eb1218bf47e	ALTA
173	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	17	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:20:39.015181-04:00", "cantidad": 1.00, "referencia": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "descripcion": "Salida automática por venta", "id_producto": 17, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 17, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	6736bbd007c6ea34d8846c81ff8c76eef0d63b618cddc30c5cc18eb1218bf47e	7bf16f65ba54a662d672ae916a0ba1929f161c3999a691885eef7416f52add63	ALTA
174	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	\N	{"cantidad": 1.00, "id_venta": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "subtotal": 6.50, "created_at": "2026-06-12T00:20:39.015181-04:00", "id_detalle": 18, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	7bf16f65ba54a662d672ae916a0ba1929f161c3999a691885eef7416f52add63	8628876146a7632d627795588f7607f9f92a5289dca44f8b41a883bd6a4e326c	NORMAL
175	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	8628876146a7632d627795588f7607f9f92a5289dca44f8b41a883bd6a4e326c	ee4a7814ee1ca08438c76396fcba9dadbac3d6adf40132372623c6000f1fe75e	ALTA
176	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:20:39.015181-04:00", "cantidad": 1.00, "referencia": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 18, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	ee4a7814ee1ca08438c76396fcba9dadbac3d6adf40132372623c6000f1fe75e	b8432fbdf9f4f74cfb18f3b74e002d6f204617d1add440b9f27b3f80f7f4b3cb	ALTA
177	2026-06-12 00:20:39.015181-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	41d6c0a6-50ed-49b4-8d22-674de6cf9dad	{"fecha": "2026-06-12T00:20:39.015181-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:20:39.015181-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T00:20:39.015181-04:00", "total": 60.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "41d6c0a6-50ed-49b4-8d22-674de6cf9dad", "impuesto": 7.87, "subtotal": 60.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:20:39.015181-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	b8432fbdf9f4f74cfb18f3b74e002d6f204617d1add440b9f27b3f80f7f4b3cb	31a8290e46d336d83a3382231ec73dcd2b37c155140db3046e152da0b0b4f810	ALTA
178	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	090ae236-2aa4-45e8-9212-388cfc782aee	\N	{"fecha": "2026-06-12T00:26:06.580766-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "090ae236-2aa4-45e8-9212-388cfc782aee", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:26:06.580766-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	31a8290e46d336d83a3382231ec73dcd2b37c155140db3046e152da0b0b4f810	ba34a1b22170a33c47344dc88cc8f010c3a938785fb93f6953ba831c3eac2222	ALTA
179	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	090ae236-2aa4-45e8-9212-388cfc782aee	\N	{"cantidad": 1.00, "id_venta": "090ae236-2aa4-45e8-9212-388cfc782aee", "subtotal": 16.00, "created_at": "2026-06-12T00:26:06.580766-04:00", "id_detalle": 19, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	ba34a1b22170a33c47344dc88cc8f010c3a938785fb93f6953ba831c3eac2222	442b2fefabe586cfae7ae23910fa6c665715ce027262b8adb519e1461cc7af93	NORMAL
180	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	442b2fefabe586cfae7ae23910fa6c665715ce027262b8adb519e1461cc7af93	564512844c0471bbccfa1e8154983c4cd425a8bd9c941ff42872b67fb9f1fcc7	ALTA
181	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:26:06.580766-04:00", "cantidad": 1.00, "referencia": "090ae236-2aa4-45e8-9212-388cfc782aee", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 19, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	564512844c0471bbccfa1e8154983c4cd425a8bd9c941ff42872b67fb9f1fcc7	409f36bd6eca3f082a5fbc4b02c18bbaea5c93b1d07128867060ab48fb143cf6	ALTA
182	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	090ae236-2aa4-45e8-9212-388cfc782aee	\N	{"cantidad": 1.00, "id_venta": "090ae236-2aa4-45e8-9212-388cfc782aee", "subtotal": 6.50, "created_at": "2026-06-12T00:26:06.580766-04:00", "id_detalle": 20, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	409f36bd6eca3f082a5fbc4b02c18bbaea5c93b1d07128867060ab48fb143cf6	9d68135cfd84906c768abe0b511e3364b36c4939593abe84579c65a45c148a8b	NORMAL
183	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	9d68135cfd84906c768abe0b511e3364b36c4939593abe84579c65a45c148a8b	e858b914b78c7152717a2d7ee523530d0234355bc2e701d6ecfb1014848ece01	ALTA
184	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:26:06.580766-04:00", "cantidad": 1.00, "referencia": "090ae236-2aa4-45e8-9212-388cfc782aee", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 20, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 78.00}	::1	\N	e858b914b78c7152717a2d7ee523530d0234355bc2e701d6ecfb1014848ece01	6c0c44f71844e5021f38283c7405bb98a4fd030ad96565999886a67d207ab6cd	ALTA
185	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	090ae236-2aa4-45e8-9212-388cfc782aee	\N	{"cantidad": 1.00, "id_venta": "090ae236-2aa4-45e8-9212-388cfc782aee", "subtotal": 5.00, "created_at": "2026-06-12T00:26:06.580766-04:00", "id_detalle": 21, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	6c0c44f71844e5021f38283c7405bb98a4fd030ad96565999886a67d207ab6cd	db03979a13620bd59295af7d3d90a8bb46fe31f79f1a6eb937c4c7611b2cb1e9	NORMAL
186	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	db03979a13620bd59295af7d3d90a8bb46fe31f79f1a6eb937c4c7611b2cb1e9	11286be3ca6f2a02fb8f99ab8d4da63879464a23931a709fe8ec39211e874c28	ALTA
187	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:26:06.580766-04:00", "cantidad": 1.00, "referencia": "090ae236-2aa4-45e8-9212-388cfc782aee", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 21, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	11286be3ca6f2a02fb8f99ab8d4da63879464a23931a709fe8ec39211e874c28	0c44509ab5ae1f2835686979c5e0ac9b1ce6c5f56be2bd11e20b4351d9b0d9f6	ALTA
188	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	090ae236-2aa4-45e8-9212-388cfc782aee	\N	{"cantidad": 1.00, "id_venta": "090ae236-2aa4-45e8-9212-388cfc782aee", "subtotal": 0.70, "created_at": "2026-06-12T00:26:06.580766-04:00", "id_detalle": 22, "id_producto": 18, "precio_unitario": 0.70}	::1	\N	0c44509ab5ae1f2835686979c5e0ac9b1ce6c5f56be2bd11e20b4351d9b0d9f6	a92a022b8b4b45fba36612ced4b1253c80e37ebb5460ec5c9feb46938677e24c	NORMAL
189	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	18	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 18, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_producto": 18, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	a92a022b8b4b45fba36612ced4b1253c80e37ebb5460ec5c9feb46938677e24c	d59da1f76619d17e2a40c70fb0661ffa77a25ab979da1694e0e02cf44650a32d	ALTA
190	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	18	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:26:06.580766-04:00", "cantidad": 1.00, "referencia": "090ae236-2aa4-45e8-9212-388cfc782aee", "descripcion": "Salida automática por venta", "id_producto": 18, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 22, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	d59da1f76619d17e2a40c70fb0661ffa77a25ab979da1694e0e02cf44650a32d	64c386cbc9bc2669a11da9d16f87c633fbcb9a6a9e271d15cff964f12a29ebc9	ALTA
202	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	dc0b8cbf-2727-4975-a001-f4010a889f68	\N	{"cantidad": 1.00, "id_venta": "dc0b8cbf-2727-4975-a001-f4010a889f68", "subtotal": 7.50, "created_at": "2026-06-12T00:26:14.147878-04:00", "id_detalle": 26, "id_producto": 2, "precio_unitario": 7.50}	::1	\N	e50736080c9a95d6ddf87fbe4569c669b1f5d40bdcc4043fc99d494ffd116127	e73f299831db5b3497e323436a3bd68680e86e815555c73c977471848499d9fb	NORMAL
191	2026-06-12 00:26:06.580766-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	090ae236-2aa4-45e8-9212-388cfc782aee	{"fecha": "2026-06-12T00:26:06.580766-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "090ae236-2aa4-45e8-9212-388cfc782aee", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:26:06.580766-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T00:26:06.580766-04:00", "total": 28.20, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "090ae236-2aa4-45e8-9212-388cfc782aee", "impuesto": 3.67, "subtotal": 28.20, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:26:06.580766-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	64c386cbc9bc2669a11da9d16f87c633fbcb9a6a9e271d15cff964f12a29ebc9	9044d1fa5ef9be829506862f0a6efb5178340d93c93788d0cb8cf64d5f1c3a4a	ALTA
192	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	dc0b8cbf-2727-4975-a001-f4010a889f68	\N	{"fecha": "2026-06-12T00:26:14.147878-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "dc0b8cbf-2727-4975-a001-f4010a889f68", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:26:14.147878-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	9044d1fa5ef9be829506862f0a6efb5178340d93c93788d0cb8cf64d5f1c3a4a	afc2a0012583837b873ef066d22e5e3ef8b99effd26d59833ff361d773afa283	ALTA
193	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	dc0b8cbf-2727-4975-a001-f4010a889f68	\N	{"cantidad": 1.00, "id_venta": "dc0b8cbf-2727-4975-a001-f4010a889f68", "subtotal": 20.00, "created_at": "2026-06-12T00:26:14.147878-04:00", "id_detalle": 23, "id_producto": 14, "precio_unitario": 20.00}	::1	\N	afc2a0012583837b873ef066d22e5e3ef8b99effd26d59833ff361d773afa283	ae8dc2cc73aa6907b6d7607ce7a63c8fc0b1de214851fbb77800641844824794	NORMAL
194	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	14	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_producto": 14, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_producto": 14, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	ae8dc2cc73aa6907b6d7607ce7a63c8fc0b1de214851fbb77800641844824794	3e0b603b4d248e8c60c73f10927221d0840e2eb537d4764f3d64ad2b61ae0d62	ALTA
195	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	14	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:26:14.147878-04:00", "cantidad": 1.00, "referencia": "dc0b8cbf-2727-4975-a001-f4010a889f68", "descripcion": "Salida automática por venta", "id_producto": 14, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 23, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	3e0b603b4d248e8c60c73f10927221d0840e2eb537d4764f3d64ad2b61ae0d62	d0a43f5415c4728b46ecbd0c6a733c5ee0b140cf7915ce23c2af821c5a839029	ALTA
196	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	dc0b8cbf-2727-4975-a001-f4010a889f68	\N	{"cantidad": 1.00, "id_venta": "dc0b8cbf-2727-4975-a001-f4010a889f68", "subtotal": 18.00, "created_at": "2026-06-12T00:26:14.147878-04:00", "id_detalle": 24, "id_producto": 15, "precio_unitario": 18.00}	::1	\N	d0a43f5415c4728b46ecbd0c6a733c5ee0b140cf7915ce23c2af821c5a839029	55da7dd892d2961bb7372dc2ed10dd889a7c1b71327310636eb77ce84eadcec1	NORMAL
197	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	15	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 15, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_producto": 15, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	55da7dd892d2961bb7372dc2ed10dd889a7c1b71327310636eb77ce84eadcec1	8968b8ebac4c3f2b69be284b57dbea2c63b7eb4bd1047f0f8ad72e4a4e7af353	ALTA
198	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	15	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:26:14.147878-04:00", "cantidad": 1.00, "referencia": "dc0b8cbf-2727-4975-a001-f4010a889f68", "descripcion": "Salida automática por venta", "id_producto": 15, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 24, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	8968b8ebac4c3f2b69be284b57dbea2c63b7eb4bd1047f0f8ad72e4a4e7af353	323cef907ca4a9c43ceb8f575c6e3ebbf583aff1b04b5f3854ef14a3518f866b	ALTA
199	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	dc0b8cbf-2727-4975-a001-f4010a889f68	\N	{"cantidad": 1.00, "id_venta": "dc0b8cbf-2727-4975-a001-f4010a889f68", "subtotal": 8.50, "created_at": "2026-06-12T00:26:14.147878-04:00", "id_detalle": 25, "id_producto": 1, "precio_unitario": 8.50}	::1	\N	323cef907ca4a9c43ceb8f575c6e3ebbf583aff1b04b5f3854ef14a3518f866b	1dd0dd19684474d82b03084dced21e8f56ea28761a1737f36cb128efb5ecfe2b	NORMAL
200	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	1	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T22:24:54.027174-04:00", "id_producto": 1, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_producto": 1, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	1dd0dd19684474d82b03084dced21e8f56ea28761a1737f36cb128efb5ecfe2b	fe7ea81892b34a544f2a7dde3fb8959b1440679ec1141d7f925a9434e9479a91	ALTA
201	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	1	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:26:14.147878-04:00", "cantidad": 1.00, "referencia": "dc0b8cbf-2727-4975-a001-f4010a889f68", "descripcion": "Salida automática por venta", "id_producto": 1, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 25, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 78.00}	::1	\N	fe7ea81892b34a544f2a7dde3fb8959b1440679ec1141d7f925a9434e9479a91	e50736080c9a95d6ddf87fbe4569c669b1f5d40bdcc4043fc99d494ffd116127	ALTA
203	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	2	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:15:23.356919-04:00", "id_producto": 2, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_producto": 2, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e73f299831db5b3497e323436a3bd68680e86e815555c73c977471848499d9fb	8306f72d6ad6bdfad8f527ea66b30e90c0d3dd42d2dc8e18078980f8459d18b7	ALTA
204	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	2	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:26:14.147878-04:00", "cantidad": 1.00, "referencia": "dc0b8cbf-2727-4975-a001-f4010a889f68", "descripcion": "Salida automática por venta", "id_producto": 2, "id_sucursal": 1, "stock_nuevo": 76.00, "id_movimiento": 26, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 77.00}	::1	\N	8306f72d6ad6bdfad8f527ea66b30e90c0d3dd42d2dc8e18078980f8459d18b7	4b426e61ce8fb650284b1abb84bb47e6df92b7b8e2801c3185c29fb95644c693	ALTA
205	2026-06-12 00:26:14.147878-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	dc0b8cbf-2727-4975-a001-f4010a889f68	{"fecha": "2026-06-12T00:26:14.147878-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "dc0b8cbf-2727-4975-a001-f4010a889f68", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:26:14.147878-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T00:26:14.147878-04:00", "total": 54.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "dc0b8cbf-2727-4975-a001-f4010a889f68", "impuesto": 7.02, "subtotal": 54.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:26:14.147878-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	4b426e61ce8fb650284b1abb84bb47e6df92b7b8e2801c3185c29fb95644c693	9a4b0241454b44f952e4d4a70954314adda2199d3681f9e52352fc7afdf40f6c	ALTA
206	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	8b4e043f-50b1-415d-8e7f-a4b31858fffc	\N	{"fecha": "2026-06-12T00:30:31.148449-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:30:31.148449-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	9a4b0241454b44f952e4d4a70954314adda2199d3681f9e52352fc7afdf40f6c	edf450414ed647b52bd5bc1f2da4726c368fe54f7bb9aa9498761037e0d084c5	ALTA
207	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	8b4e043f-50b1-415d-8e7f-a4b31858fffc	\N	{"cantidad": 1.00, "id_venta": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "subtotal": 10.50, "created_at": "2026-06-12T00:30:31.148449-04:00", "id_detalle": 27, "id_producto": 9, "precio_unitario": 10.50}	::1	\N	edf450414ed647b52bd5bc1f2da4726c368fe54f7bb9aa9498761037e0d084c5	2332d434aef0a05b7c5b46151bd782ca99d1d79dddad70e70db4f5cc17392147	NORMAL
208	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	9	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_producto": 9, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_producto": 9, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	2332d434aef0a05b7c5b46151bd782ca99d1d79dddad70e70db4f5cc17392147	4c381c79ee5df3e52407570e9e743095f11355992176c9ef2fdf9ba2640ea59a	ALTA
209	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	9	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:30:31.148449-04:00", "cantidad": 1.00, "referencia": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "descripcion": "Salida automática por venta", "id_producto": 9, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 27, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 78.00}	::1	\N	4c381c79ee5df3e52407570e9e743095f11355992176c9ef2fdf9ba2640ea59a	01538198dccef7ee9eb94588c25540b17291318ad12b307cee16fb525b176395	ALTA
210	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	8b4e043f-50b1-415d-8e7f-a4b31858fffc	\N	{"cantidad": 1.00, "id_venta": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "subtotal": 17.50, "created_at": "2026-06-12T00:30:31.148449-04:00", "id_detalle": 28, "id_producto": 16, "precio_unitario": 17.50}	::1	\N	01538198dccef7ee9eb94588c25540b17291318ad12b307cee16fb525b176395	2467c34fd4bcf38ac03c35a75064fe5f4523fbec734cb7f0b1b52429bd9746d5	NORMAL
211	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	16	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 75.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 74.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	2467c34fd4bcf38ac03c35a75064fe5f4523fbec734cb7f0b1b52429bd9746d5	fb8d6eed24715759203a6ac4dc23d3d526376688f4d180e68e2b3807c566993b	ALTA
212	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	16	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:30:31.148449-04:00", "cantidad": 1.00, "referencia": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "descripcion": "Salida automática por venta", "id_producto": 16, "id_sucursal": 1, "stock_nuevo": 74.00, "id_movimiento": 28, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 75.00}	::1	\N	fb8d6eed24715759203a6ac4dc23d3d526376688f4d180e68e2b3807c566993b	eac45dedc8efbfe99750da3715a6561081fac144335a238ebd86c5e35fdeb736	ALTA
213	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	8b4e043f-50b1-415d-8e7f-a4b31858fffc	\N	{"cantidad": 1.00, "id_venta": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "subtotal": 18.00, "created_at": "2026-06-12T00:30:31.148449-04:00", "id_detalle": 29, "id_producto": 17, "precio_unitario": 18.00}	::1	\N	eac45dedc8efbfe99750da3715a6561081fac144335a238ebd86c5e35fdeb736	2e2776943ef940f0daef63a9aeeb6482ec9bc8946155d20a26f2a075a5c80630	NORMAL
214	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	17	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_producto": 17, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_producto": 17, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	2e2776943ef940f0daef63a9aeeb6482ec9bc8946155d20a26f2a075a5c80630	2b82a856b3e263f5c63ea70f9f881ad2bd3e79df52cacfcc8d6437cb05005ef2	ALTA
215	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	17	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:30:31.148449-04:00", "cantidad": 1.00, "referencia": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "descripcion": "Salida automática por venta", "id_producto": 17, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 29, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	2b82a856b3e263f5c63ea70f9f881ad2bd3e79df52cacfcc8d6437cb05005ef2	c5e9cf781b17f85472e312c245cd094223166fb6217ec0cae39795d12b610bfc	ALTA
216	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	8b4e043f-50b1-415d-8e7f-a4b31858fffc	\N	{"cantidad": 1.00, "id_venta": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "subtotal": 7.00, "created_at": "2026-06-12T00:30:31.148449-04:00", "id_detalle": 30, "id_producto": 5, "precio_unitario": 7.00}	::1	\N	c5e9cf781b17f85472e312c245cd094223166fb6217ec0cae39795d12b610bfc	9b1bed8907b92ecdd5fc115dceb722c3a50a177e7231f6cc173754d8e6ade6ba	NORMAL
217	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	5	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T22:24:54.027174-04:00", "id_producto": 5, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_producto": 5, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	9b1bed8907b92ecdd5fc115dceb722c3a50a177e7231f6cc173754d8e6ade6ba	364cc3bbb1b7e9bc6656881b6d59429fc4fa4f6f693ec9a0b794e7247367bc77	ALTA
218	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	5	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:30:31.148449-04:00", "cantidad": 1.00, "referencia": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "descripcion": "Salida automática por venta", "id_producto": 5, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 30, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	364cc3bbb1b7e9bc6656881b6d59429fc4fa4f6f693ec9a0b794e7247367bc77	cb2a99fb68c4ffd707faf5e3dcafe06263b6797117756ad1f5868aec295be8ba	ALTA
219	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	8b4e043f-50b1-415d-8e7f-a4b31858fffc	\N	{"cantidad": 1.00, "id_venta": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "subtotal": 24.00, "created_at": "2026-06-12T00:30:31.148449-04:00", "id_detalle": 31, "id_producto": 7, "precio_unitario": 24.00}	::1	\N	cb2a99fb68c4ffd707faf5e3dcafe06263b6797117756ad1f5868aec295be8ba	a47c3a19af09ea2e83aa8c0852ccfb289a2f66da2633e6a49abcd2ebe407e840	NORMAL
220	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	7	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 7, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_producto": 7, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	a47c3a19af09ea2e83aa8c0852ccfb289a2f66da2633e6a49abcd2ebe407e840	68bc448355837a50e332abf7db2b1d93fe47e6db2182517c24be91691717b834	ALTA
221	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	7	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:30:31.148449-04:00", "cantidad": 1.00, "referencia": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "descripcion": "Salida automática por venta", "id_producto": 7, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 31, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	68bc448355837a50e332abf7db2b1d93fe47e6db2182517c24be91691717b834	1efedce9953f83aa9f193adf51cbf5b2948d38f9f0de96fbda6f0e8664a6dfae	ALTA
222	2026-06-12 00:30:31.148449-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	8b4e043f-50b1-415d-8e7f-a4b31858fffc	{"fecha": "2026-06-12T00:30:31.148449-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:30:31.148449-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T00:30:31.148449-04:00", "total": 77.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "8b4e043f-50b1-415d-8e7f-a4b31858fffc", "impuesto": 10.01, "subtotal": 77.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:30:31.148449-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	1efedce9953f83aa9f193adf51cbf5b2948d38f9f0de96fbda6f0e8664a6dfae	bb064543d29d554ab8738d125c0b61f2535513b018bbc4cf1e9fe78885f542ed	ALTA
223	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	be798220-758b-43c5-9546-5149d40275a7	\N	{"fecha": "2026-06-12T00:31:02.251429-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "be798220-758b-43c5-9546-5149d40275a7", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:31:02.251429-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:31:02.251429-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	bb064543d29d554ab8738d125c0b61f2535513b018bbc4cf1e9fe78885f542ed	90aaa4a8e91126609d00fbffcc6b08fc50d0ff65da07958028cbdb3b20d6f20e	ALTA
224	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	be798220-758b-43c5-9546-5149d40275a7	\N	{"cantidad": 3.00, "id_venta": "be798220-758b-43c5-9546-5149d40275a7", "subtotal": 52.50, "created_at": "2026-06-12T00:31:02.251429-04:00", "id_detalle": 32, "id_producto": 16, "precio_unitario": 17.50}	::1	\N	90aaa4a8e91126609d00fbffcc6b08fc50d0ff65da07958028cbdb3b20d6f20e	93b5068d9025adfb98e0f20e3e280be3fa179785e54ed3576c940ec966a7d55d	NORMAL
225	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	16	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 74.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:31:02.251429-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 71.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	93b5068d9025adfb98e0f20e3e280be3fa179785e54ed3576c940ec966a7d55d	83733f783ddebbe146b57cbfd68937584517b7b6e56d014aeed6f3868b65a120	ALTA
226	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	16	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:31:02.251429-04:00", "cantidad": 3.00, "referencia": "be798220-758b-43c5-9546-5149d40275a7", "descripcion": "Salida automática por venta", "id_producto": 16, "id_sucursal": 1, "stock_nuevo": 71.00, "id_movimiento": 32, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 74.00}	::1	\N	83733f783ddebbe146b57cbfd68937584517b7b6e56d014aeed6f3868b65a120	23d11608b7ed01eda378a9a65121a9e683d3fce9afd115c5838a38fc687cdd65	ALTA
227	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	be798220-758b-43c5-9546-5149d40275a7	\N	{"cantidad": 1.00, "id_venta": "be798220-758b-43c5-9546-5149d40275a7", "subtotal": 5.00, "created_at": "2026-06-12T00:31:02.251429-04:00", "id_detalle": 33, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	23d11608b7ed01eda378a9a65121a9e683d3fce9afd115c5838a38fc687cdd65	f94eaa6886686f7b1f29e4612aec1f9e55ab2852298a0d5ab6025b61a5b80e80	NORMAL
228	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:31:02.251429-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	f94eaa6886686f7b1f29e4612aec1f9e55ab2852298a0d5ab6025b61a5b80e80	052390894e0b2ad6bf28dbd3b075a3f9738d977c9cc93ea5195433e735feee03	ALTA
229	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:31:02.251429-04:00", "cantidad": 1.00, "referencia": "be798220-758b-43c5-9546-5149d40275a7", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 33, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	052390894e0b2ad6bf28dbd3b075a3f9738d977c9cc93ea5195433e735feee03	ba4d3ea525988cacbfa1ff483bbb11d8022542a4ecbb4c1cbf80b13cdea25312	ALTA
230	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	be798220-758b-43c5-9546-5149d40275a7	\N	{"cantidad": 4.00, "id_venta": "be798220-758b-43c5-9546-5149d40275a7", "subtotal": 26.00, "created_at": "2026-06-12T00:31:02.251429-04:00", "id_detalle": 34, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	ba4d3ea525988cacbfa1ff483bbb11d8022542a4ecbb4c1cbf80b13cdea25312	9175ce2274e27a36f6784dfe73c2373d2f05bf343db094e4a69973ff28c5538a	NORMAL
231	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:31:02.251429-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 73.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	9175ce2274e27a36f6784dfe73c2373d2f05bf343db094e4a69973ff28c5538a	1743ba4aaf473c21a258f6349021c6cec0de72ca8c1422e425f68656f3751d18	ALTA
232	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:31:02.251429-04:00", "cantidad": 4.00, "referencia": "be798220-758b-43c5-9546-5149d40275a7", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 73.00, "id_movimiento": 34, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 77.00}	::1	\N	1743ba4aaf473c21a258f6349021c6cec0de72ca8c1422e425f68656f3751d18	54c4cea7d2f6396dce0cb541ac259a6515fb61167a14e44dae90e09d74460ef8	ALTA
233	2026-06-12 00:31:02.251429-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	be798220-758b-43c5-9546-5149d40275a7	{"fecha": "2026-06-12T00:31:02.251429-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "be798220-758b-43c5-9546-5149d40275a7", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:31:02.251429-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:31:02.251429-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T00:31:02.251429-04:00", "total": 83.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "be798220-758b-43c5-9546-5149d40275a7", "impuesto": 10.86, "subtotal": 83.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:31:02.251429-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:31:02.251429-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	54c4cea7d2f6396dce0cb541ac259a6515fb61167a14e44dae90e09d74460ef8	840edc24ce7f60a5b7d3d7aa6558769c537d30e9190085a790e6cfa878ae190b	ALTA
234	2026-06-12 00:31:21.260166-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	1c5ea7d4-ee25-4163-af2c-de5d8f59bb46	\N	{"fecha": "2026-06-12T00:31:21.260166-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "1c5ea7d4-ee25-4163-af2c-de5d8f59bb46", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:31:21.260166-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:31:21.260166-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	840edc24ce7f60a5b7d3d7aa6558769c537d30e9190085a790e6cfa878ae190b	6c6909705487be82fde5e19c28bf4c25e2a2200ac5ac3a84aac41f7bc70ccfb5	ALTA
235	2026-06-12 00:31:21.260166-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	1c5ea7d4-ee25-4163-af2c-de5d8f59bb46	\N	{"cantidad": 1.00, "id_venta": "1c5ea7d4-ee25-4163-af2c-de5d8f59bb46", "subtotal": 18.00, "created_at": "2026-06-12T00:31:21.260166-04:00", "id_detalle": 35, "id_producto": 15, "precio_unitario": 18.00}	::1	\N	6c6909705487be82fde5e19c28bf4c25e2a2200ac5ac3a84aac41f7bc70ccfb5	1b9bce607b289b8bcfe68f9f890702a8267ef43c81a0d7309943141e5211c85e	NORMAL
236	2026-06-12 00:31:21.260166-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	15	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_producto": 15, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-12T00:31:21.260166-04:00", "id_producto": 15, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	1b9bce607b289b8bcfe68f9f890702a8267ef43c81a0d7309943141e5211c85e	5e4b74d7889472d176fd2bf692f8327a014578e747abf73dfc7f10d5fda8c808	ALTA
237	2026-06-12 00:31:21.260166-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	15	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:31:21.260166-04:00", "cantidad": 1.00, "referencia": "1c5ea7d4-ee25-4163-af2c-de5d8f59bb46", "descripcion": "Salida automática por venta", "id_producto": 15, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 35, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	5e4b74d7889472d176fd2bf692f8327a014578e747abf73dfc7f10d5fda8c808	0702fcab219659ec4e0c6dbf97efb908d4e7838f457dd2768865dfdc90ce44cf	ALTA
238	2026-06-12 00:31:21.260166-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	1c5ea7d4-ee25-4163-af2c-de5d8f59bb46	\N	{"cantidad": 1.00, "id_venta": "1c5ea7d4-ee25-4163-af2c-de5d8f59bb46", "subtotal": 20.00, "created_at": "2026-06-12T00:31:21.260166-04:00", "id_detalle": 36, "id_producto": 14, "precio_unitario": 20.00}	::1	\N	0702fcab219659ec4e0c6dbf97efb908d4e7838f457dd2768865dfdc90ce44cf	3636a0f1fa99720bf6113b4b4e5214d850cbc0864ee8870cc83235743ee279f1	NORMAL
239	2026-06-12 00:31:21.260166-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	14	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_producto": 14, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-12T00:31:21.260166-04:00", "id_producto": 14, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	3636a0f1fa99720bf6113b4b4e5214d850cbc0864ee8870cc83235743ee279f1	aa3e0d69470daf713372f114c4576a91b1203632ef5cc52397cde598783259c4	ALTA
240	2026-06-12 00:31:21.260166-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	14	\N	{"tipo": "VENTA", "fecha": "2026-06-12T00:31:21.260166-04:00", "cantidad": 1.00, "referencia": "1c5ea7d4-ee25-4163-af2c-de5d8f59bb46", "descripcion": "Salida automática por venta", "id_producto": 14, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 36, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 78.00}	::1	\N	aa3e0d69470daf713372f114c4576a91b1203632ef5cc52397cde598783259c4	de48e07787d7a698ac26450b8e8a6a7824a3a7b6b521c4a9218597130634dd9d	ALTA
241	2026-06-12 00:31:21.260166-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	1c5ea7d4-ee25-4163-af2c-de5d8f59bb46	{"fecha": "2026-06-12T00:31:21.260166-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "1c5ea7d4-ee25-4163-af2c-de5d8f59bb46", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:31:21.260166-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:31:21.260166-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T00:31:21.260166-04:00", "total": 38.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "1c5ea7d4-ee25-4163-af2c-de5d8f59bb46", "impuesto": 4.94, "subtotal": 38.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T00:31:21.260166-04:00", "id_cliente": null, "updated_at": "2026-06-12T00:31:21.260166-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	de48e07787d7a698ac26450b8e8a6a7824a3a7b6b521c4a9218597130634dd9d	dd542eccd39c5c9f33e9b82b95d1f89ebf1983363553cd37eab30ad7f1c8eb69	ALTA
242	2026-06-12 08:40:57.947466-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-11T23:26:45.051914-04:00", "id_sucursal": null, "last_login_at": "2026-06-11T23:26:45.051914-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T08:40:57.947466-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T08:40:57.947466-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	dd542eccd39c5c9f33e9b82b95d1f89ebf1983363553cd37eab30ad7f1c8eb69	f2d2462e30c3568fabcf5727a3d4ba4c059fa9e1ef47a7c4d5da8be3651e2ff5	ALTA
243	2026-06-12 08:41:03.25697-04	postgres	admin	ADMIN	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T08:40:57.947466-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T08:40:57.947466-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T08:41:03.25697-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T08:41:03.25697-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	f2d2462e30c3568fabcf5727a3d4ba4c059fa9e1ef47a7c4d5da8be3651e2ff5	2751769d0e0bff3ef902a8d3d353b55eeb1edf732de901aed9e96bd85345e70a	ALTA
244	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	255420f2-cdaf-4583-a92f-425d324c4d56	\N	{"fecha": "2026-06-12T08:41:48.046703-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "255420f2-cdaf-4583-a92f-425d324c4d56", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T08:41:48.046703-04:00", "id_cliente": null, "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	2751769d0e0bff3ef902a8d3d353b55eeb1edf732de901aed9e96bd85345e70a	63708f5ad342f2106a2829c426b3ce4079a201dbec7050709b424d96f5e0044d	ALTA
245	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	255420f2-cdaf-4583-a92f-425d324c4d56	\N	{"cantidad": 1.00, "id_venta": "255420f2-cdaf-4583-a92f-425d324c4d56", "subtotal": 5.00, "created_at": "2026-06-12T08:41:48.046703-04:00", "id_detalle": 37, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	63708f5ad342f2106a2829c426b3ce4079a201dbec7050709b424d96f5e0044d	057958c77495c281066d5753af2bf898d88b523cc406e68054c460f53d3630f0	NORMAL
246	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:31:02.251429-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	057958c77495c281066d5753af2bf898d88b523cc406e68054c460f53d3630f0	51fdac2f31ab282afd13a7cc993b2c67246c550285643991a6484a22f46f1219	ALTA
247	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T08:41:48.046703-04:00", "cantidad": 1.00, "referencia": "255420f2-cdaf-4583-a92f-425d324c4d56", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 37, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 78.00}	::1	\N	51fdac2f31ab282afd13a7cc993b2c67246c550285643991a6484a22f46f1219	2de075b28b1532304cc722f4de6c6c3b25c24474871f83999f2545d88f812708	ALTA
248	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	255420f2-cdaf-4583-a92f-425d324c4d56	\N	{"cantidad": 1.00, "id_venta": "255420f2-cdaf-4583-a92f-425d324c4d56", "subtotal": 6.50, "created_at": "2026-06-12T08:41:48.046703-04:00", "id_detalle": 38, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	2de075b28b1532304cc722f4de6c6c3b25c24474871f83999f2545d88f812708	155572fc8cd11d4f643f04923b8d788c714b8d850645cb25a4e87d8d940c5dd0	NORMAL
249	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:31:02.251429-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 73.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 72.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	155572fc8cd11d4f643f04923b8d788c714b8d850645cb25a4e87d8d940c5dd0	f9f02317657431b63a6143ce37698ebdbb12b3ef72bd6ec6ff7635c59303010b	ALTA
250	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T08:41:48.046703-04:00", "cantidad": 1.00, "referencia": "255420f2-cdaf-4583-a92f-425d324c4d56", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 72.00, "id_movimiento": 38, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 73.00}	::1	\N	f9f02317657431b63a6143ce37698ebdbb12b3ef72bd6ec6ff7635c59303010b	ef983bd81063ca5094c3dba19f03b96c127aec0016be14b46664dd1f60cd59d8	ALTA
251	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	255420f2-cdaf-4583-a92f-425d324c4d56	\N	{"cantidad": 1.00, "id_venta": "255420f2-cdaf-4583-a92f-425d324c4d56", "subtotal": 16.00, "created_at": "2026-06-12T08:41:48.046703-04:00", "id_detalle": 39, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	ef983bd81063ca5094c3dba19f03b96c127aec0016be14b46664dd1f60cd59d8	30f2d5fe6be212040bfed5b814d72e9606ce6663ee0ab375f1ae264a453613ba	NORMAL
252	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	30f2d5fe6be212040bfed5b814d72e9606ce6663ee0ab375f1ae264a453613ba	d2751da4448287b8c9909b300d3d5c74b78ae8fc0610fc1fcdc340daa3a650af	ALTA
253	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T08:41:48.046703-04:00", "cantidad": 1.00, "referencia": "255420f2-cdaf-4583-a92f-425d324c4d56", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 39, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 78.00}	::1	\N	d2751da4448287b8c9909b300d3d5c74b78ae8fc0610fc1fcdc340daa3a650af	808aab86cf35776101632703910054a4c2beb85bc7195e17125ebe75dc0f0db1	ALTA
254	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	255420f2-cdaf-4583-a92f-425d324c4d56	\N	{"cantidad": 1.00, "id_venta": "255420f2-cdaf-4583-a92f-425d324c4d56", "subtotal": 10.00, "created_at": "2026-06-12T08:41:48.046703-04:00", "id_detalle": 40, "id_producto": 6, "precio_unitario": 10.00}	::1	\N	808aab86cf35776101632703910054a4c2beb85bc7195e17125ebe75dc0f0db1	0b8ed010375ef5a85f471532e1908495298c883a118b11989fb9a140034ac2fc	NORMAL
255	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	6	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T00:17:16.78786-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	0b8ed010375ef5a85f471532e1908495298c883a118b11989fb9a140034ac2fc	6a2e7eea6412cfb8c0f4452e5fc2b3eb38e1fa34a7bd172223e1584aa81d6815	ALTA
256	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	6	\N	{"tipo": "VENTA", "fecha": "2026-06-12T08:41:48.046703-04:00", "cantidad": 1.00, "referencia": "255420f2-cdaf-4583-a92f-425d324c4d56", "descripcion": "Salida automática por venta", "id_producto": 6, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 40, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 78.00}	::1	\N	6a2e7eea6412cfb8c0f4452e5fc2b3eb38e1fa34a7bd172223e1584aa81d6815	cc71e11e080c7931493b0dbfcf06bf597235b38bbe31f8e3956a5ed8ff81c1a2	ALTA
257	2026-06-12 08:41:48.046703-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	255420f2-cdaf-4583-a92f-425d324c4d56	{"fecha": "2026-06-12T08:41:48.046703-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "255420f2-cdaf-4583-a92f-425d324c4d56", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T08:41:48.046703-04:00", "id_cliente": null, "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T08:41:48.046703-04:00", "total": 37.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "255420f2-cdaf-4583-a92f-425d324c4d56", "impuesto": 4.88, "subtotal": 37.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T08:41:48.046703-04:00", "id_cliente": null, "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	cc71e11e080c7931493b0dbfcf06bf597235b38bbe31f8e3956a5ed8ff81c1a2	67b22cd9f98c22665e68eaa23c350bbdbcae93764cb224470ada5a72b5e096eb	ALTA
258	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	c8e19133-2280-4d00-9aa9-6f117b2ed085	\N	{"fecha": "2026-06-12T09:08:01.246131-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "c8e19133-2280-4d00-9aa9-6f117b2ed085", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T09:08:01.246131-04:00", "id_cliente": null, "updated_at": "2026-06-12T09:08:01.246131-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	67b22cd9f98c22665e68eaa23c350bbdbcae93764cb224470ada5a72b5e096eb	c58f89ec3e0cc73a820cb2abcfa6da2660c3bace4daa37d2e62ccdc5c404a4ef	ALTA
259	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	c8e19133-2280-4d00-9aa9-6f117b2ed085	\N	{"cantidad": 3.00, "id_venta": "c8e19133-2280-4d00-9aa9-6f117b2ed085", "subtotal": 22.50, "created_at": "2026-06-12T09:08:01.246131-04:00", "id_detalle": 41, "id_producto": 2, "precio_unitario": 7.50}	::1	\N	c58f89ec3e0cc73a820cb2abcfa6da2660c3bace4daa37d2e62ccdc5c404a4ef	bf05172ec28b2b7c4192bacd61c4457c06c98000d812e53b08173c9411bd2731	NORMAL
260	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	2	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_producto": 2, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T09:08:01.246131-04:00", "id_producto": 2, "id_sucursal": 1, "stock_actual": 73.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	bf05172ec28b2b7c4192bacd61c4457c06c98000d812e53b08173c9411bd2731	a53a8c3ada8427d01d12bae5fc619f7bedd603320cdcdb3f78264e2fa9ecf8fc	ALTA
261	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	2	\N	{"tipo": "VENTA", "fecha": "2026-06-12T09:08:01.246131-04:00", "cantidad": 3.00, "referencia": "c8e19133-2280-4d00-9aa9-6f117b2ed085", "descripcion": "Salida automática por venta", "id_producto": 2, "id_sucursal": 1, "stock_nuevo": 73.00, "id_movimiento": 41, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 76.00}	::1	\N	a53a8c3ada8427d01d12bae5fc619f7bedd603320cdcdb3f78264e2fa9ecf8fc	e07174776c8821345f94a6dcd3363b3fd400ec9ba90c25a3bee72b651be3d4d0	ALTA
262	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	c8e19133-2280-4d00-9aa9-6f117b2ed085	\N	{"cantidad": 1.00, "id_venta": "c8e19133-2280-4d00-9aa9-6f117b2ed085", "subtotal": 8.00, "created_at": "2026-06-12T09:08:01.246131-04:00", "id_detalle": 42, "id_producto": 10, "precio_unitario": 8.00}	::1	\N	e07174776c8821345f94a6dcd3363b3fd400ec9ba90c25a3bee72b651be3d4d0	84480f8584da83f32d5214dade6c7ac4af2d95752f239f638a7bb89a31e40687	NORMAL
263	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	10	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T00:20:39.015181-04:00", "id_producto": 10, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T09:08:01.246131-04:00", "id_producto": 10, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	84480f8584da83f32d5214dade6c7ac4af2d95752f239f638a7bb89a31e40687	59f52f93ca67674392c90dc71d23fee014b76cc41f37478c0abd6c20c81d79de	ALTA
264	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	10	\N	{"tipo": "VENTA", "fecha": "2026-06-12T09:08:01.246131-04:00", "cantidad": 1.00, "referencia": "c8e19133-2280-4d00-9aa9-6f117b2ed085", "descripcion": "Salida automática por venta", "id_producto": 10, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 42, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 78.00}	::1	\N	59f52f93ca67674392c90dc71d23fee014b76cc41f37478c0abd6c20c81d79de	ed266b0ebcf8e7edea11e616a036c05f7a018c8008816ff892dcf67f8a7669a7	ALTA
265	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	c8e19133-2280-4d00-9aa9-6f117b2ed085	\N	{"cantidad": 1.00, "id_venta": "c8e19133-2280-4d00-9aa9-6f117b2ed085", "subtotal": 10.50, "created_at": "2026-06-12T09:08:01.246131-04:00", "id_detalle": 43, "id_producto": 9, "precio_unitario": 10.50}	::1	\N	ed266b0ebcf8e7edea11e616a036c05f7a018c8008816ff892dcf67f8a7669a7	97a5782ffea22c36add48a495771f7bc8d2cdd06a78945c974393abf178cdcd8	NORMAL
266	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	9	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_producto": 9, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T09:08:01.246131-04:00", "id_producto": 9, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	97a5782ffea22c36add48a495771f7bc8d2cdd06a78945c974393abf178cdcd8	432e27fd729e50d7b4ae9eef25b420bb5ee1ad2579b37080ac95f7c81627e415	ALTA
267	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	9	\N	{"tipo": "VENTA", "fecha": "2026-06-12T09:08:01.246131-04:00", "cantidad": 1.00, "referencia": "c8e19133-2280-4d00-9aa9-6f117b2ed085", "descripcion": "Salida automática por venta", "id_producto": 9, "id_sucursal": 1, "stock_nuevo": 76.00, "id_movimiento": 43, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 77.00}	::1	\N	432e27fd729e50d7b4ae9eef25b420bb5ee1ad2579b37080ac95f7c81627e415	a317bef840d5a3a7c939a33872728476b39f18857bed9fa75c317c410012590e	ALTA
268	2026-06-12 09:08:01.246131-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	c8e19133-2280-4d00-9aa9-6f117b2ed085	{"fecha": "2026-06-12T09:08:01.246131-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "c8e19133-2280-4d00-9aa9-6f117b2ed085", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T09:08:01.246131-04:00", "id_cliente": null, "updated_at": "2026-06-12T09:08:01.246131-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T09:08:01.246131-04:00", "total": 41.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "c8e19133-2280-4d00-9aa9-6f117b2ed085", "impuesto": 5.33, "subtotal": 41.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T09:08:01.246131-04:00", "id_cliente": null, "updated_at": "2026-06-12T09:08:01.246131-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	a317bef840d5a3a7c939a33872728476b39f18857bed9fa75c317c410012590e	a5ef804c97f4c2f916628313b240c896c2341f9d1de71a04b58e3c49b29f42c9	ALTA
269	2026-06-12 09:26:02.504229-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c	\N	{"fecha": "2026-06-12T09:26:02.504229-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T09:26:02.504229-04:00", "id_cliente": null, "updated_at": "2026-06-12T09:26:02.504229-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	a5ef804c97f4c2f916628313b240c896c2341f9d1de71a04b58e3c49b29f42c9	f0262311eef63ed652dc6ffe5638fb933607b1030be7ef05e0e4af07eb3505e7	ALTA
270	2026-06-12 09:26:02.504229-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c	\N	{"cantidad": 1.00, "id_venta": "9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c", "subtotal": 12.50, "created_at": "2026-06-12T09:26:02.504229-04:00", "id_detalle": 44, "id_producto": 4, "precio_unitario": 12.50}	::1	\N	f0262311eef63ed652dc6ffe5638fb933607b1030be7ef05e0e4af07eb3505e7	dcff09446931d0cf736a054b67386af651530663ae35538abe047d057c300ffe	NORMAL
271	2026-06-12 09:26:02.504229-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	4	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 4, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T09:26:02.504229-04:00", "id_producto": 4, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	dcff09446931d0cf736a054b67386af651530663ae35538abe047d057c300ffe	4ae57a027c0aad44d45761d5305e1db1157b1ccaba8aea457cd24e25e27f6f52	ALTA
272	2026-06-12 09:26:02.504229-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	4	\N	{"tipo": "VENTA", "fecha": "2026-06-12T09:26:02.504229-04:00", "cantidad": 1.00, "referencia": "9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c", "descripcion": "Salida automática por venta", "id_producto": 4, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 44, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	4ae57a027c0aad44d45761d5305e1db1157b1ccaba8aea457cd24e25e27f6f52	729b8448df0b35b860715e3669a46ae88c0391a198f5e73f4af944427b73814b	ALTA
273	2026-06-12 09:26:02.504229-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c	{"fecha": "2026-06-12T09:26:02.504229-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T09:26:02.504229-04:00", "id_cliente": null, "updated_at": "2026-06-12T09:26:02.504229-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T09:26:02.504229-04:00", "total": 12.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "9fbbc4ba-ae6e-42c3-97f7-a0ba7967708c", "impuesto": 1.63, "subtotal": 12.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T09:26:02.504229-04:00", "id_cliente": null, "updated_at": "2026-06-12T09:26:02.504229-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	729b8448df0b35b860715e3669a46ae88c0391a198f5e73f4af944427b73814b	7df0ca887f7ae2a401c0d6c58562cef61f236202bb4f0041e962583c2ae73ead	ALTA
274	2026-06-12 10:55:33.85142-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T08:41:03.25697-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T08:41:03.25697-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T10:55:33.85142-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T10:55:33.85142-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	7df0ca887f7ae2a401c0d6c58562cef61f236202bb4f0041e962583c2ae73ead	ca400a86ae7cbe09aba4e2d4e756c28e138a7104626a548eb26900908c0f2350	ALTA
275	2026-06-12 10:59:41.212714-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T10:55:33.85142-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T10:55:33.85142-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T10:59:41.212714-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T10:59:41.212714-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	ca400a86ae7cbe09aba4e2d4e756c28e138a7104626a548eb26900908c0f2350	d071b76dbe71c20ebda2452e0416d2af46b778be0d4d040edc19a1a880188c4a	ALTA
276	2026-06-12 11:52:01.454654-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	0088d017-91ff-4582-adb3-a470da717a24	\N	{"fecha": "2026-06-12T11:52:01.454654-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "0088d017-91ff-4582-adb3-a470da717a24", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T11:52:01.454654-04:00", "id_cliente": null, "updated_at": "2026-06-12T11:52:01.454654-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	d071b76dbe71c20ebda2452e0416d2af46b778be0d4d040edc19a1a880188c4a	6238e2f89ff44fa30a2bcdb2cea0eedfd4436e0752c65a9f4307dd8d7d969bea	ALTA
277	2026-06-12 11:52:01.454654-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	0088d017-91ff-4582-adb3-a470da717a24	\N	{"cantidad": 1.00, "id_venta": "0088d017-91ff-4582-adb3-a470da717a24", "subtotal": 16.00, "created_at": "2026-06-12T11:52:01.454654-04:00", "id_detalle": 45, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	6238e2f89ff44fa30a2bcdb2cea0eedfd4436e0752c65a9f4307dd8d7d969bea	a2a9be5bc51994cd05674c066f7b08ce1593796c311d69cd89acfcc3935b0bd1	NORMAL
278	2026-06-12 11:52:01.454654-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T11:52:01.454654-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	a2a9be5bc51994cd05674c066f7b08ce1593796c311d69cd89acfcc3935b0bd1	6e596daaaf0ab1c10c9fb92ee26aeb4218c8b64e871705fdfa71b5f03bb96325	ALTA
279	2026-06-12 11:52:01.454654-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T11:52:01.454654-04:00", "cantidad": 1.00, "referencia": "0088d017-91ff-4582-adb3-a470da717a24", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 76.00, "id_movimiento": 45, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 77.00}	::1	\N	6e596daaaf0ab1c10c9fb92ee26aeb4218c8b64e871705fdfa71b5f03bb96325	6498ceaf49d99f69f727ee44f68a112c3f016caf0abe571391eb634356c613e9	ALTA
280	2026-06-12 11:52:01.454654-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	0088d017-91ff-4582-adb3-a470da717a24	\N	{"cantidad": 1.00, "id_venta": "0088d017-91ff-4582-adb3-a470da717a24", "subtotal": 10.00, "created_at": "2026-06-12T11:52:01.454654-04:00", "id_detalle": 46, "id_producto": 6, "precio_unitario": 10.00}	::1	\N	6498ceaf49d99f69f727ee44f68a112c3f016caf0abe571391eb634356c613e9	ffc04b91da64262c4baa90b22c88dc23599891b44ec0396269f38b14632ab16c	NORMAL
281	2026-06-12 11:52:01.454654-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	6	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T11:52:01.454654-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	ffc04b91da64262c4baa90b22c88dc23599891b44ec0396269f38b14632ab16c	723179ac65d7ef204159c811567f2f856153d35e2ead50936478f51e7b724420	ALTA
282	2026-06-12 11:52:01.454654-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	6	\N	{"tipo": "VENTA", "fecha": "2026-06-12T11:52:01.454654-04:00", "cantidad": 1.00, "referencia": "0088d017-91ff-4582-adb3-a470da717a24", "descripcion": "Salida automática por venta", "id_producto": 6, "id_sucursal": 1, "stock_nuevo": 76.00, "id_movimiento": 46, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 77.00}	::1	\N	723179ac65d7ef204159c811567f2f856153d35e2ead50936478f51e7b724420	b5cdfb13e5e5845a4963943b360d39c9191111ad08d39e3e24782f6f0a3c28da	ALTA
283	2026-06-12 11:52:01.454654-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	0088d017-91ff-4582-adb3-a470da717a24	{"fecha": "2026-06-12T11:52:01.454654-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "0088d017-91ff-4582-adb3-a470da717a24", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T11:52:01.454654-04:00", "id_cliente": null, "updated_at": "2026-06-12T11:52:01.454654-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T11:52:01.454654-04:00", "total": 26.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "0088d017-91ff-4582-adb3-a470da717a24", "impuesto": 3.38, "subtotal": 26.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T11:52:01.454654-04:00", "id_cliente": null, "updated_at": "2026-06-12T11:52:01.454654-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	b5cdfb13e5e5845a4963943b360d39c9191111ad08d39e3e24782f6f0a3c28da	e7cfc121ce3698e429beefc2003d4433f3e369b82fca85d353e1ff63e0b05e34	ALTA
284	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	a06a61bf-2f77-40eb-85b3-892a65c45274	\N	{"fecha": "2026-06-12T11:52:12.044463-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a06a61bf-2f77-40eb-85b3-892a65c45274", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T11:52:12.044463-04:00", "id_cliente": null, "updated_at": "2026-06-12T11:52:12.044463-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	e7cfc121ce3698e429beefc2003d4433f3e369b82fca85d353e1ff63e0b05e34	c55972d433ad12484fae6f07b3963041e1b6851ec556aeae9ed0894da15055ba	ALTA
285	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	a06a61bf-2f77-40eb-85b3-892a65c45274	\N	{"cantidad": 1.00, "id_venta": "a06a61bf-2f77-40eb-85b3-892a65c45274", "subtotal": 10.00, "created_at": "2026-06-12T11:52:12.044463-04:00", "id_detalle": 47, "id_producto": 6, "precio_unitario": 10.00}	::1	\N	c55972d433ad12484fae6f07b3963041e1b6851ec556aeae9ed0894da15055ba	603b61a485018ac29f156fb46811f15c621a972aac037c4cf6bc7667d390f754	NORMAL
286	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	6	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T11:52:01.454654-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T11:52:12.044463-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 75.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	603b61a485018ac29f156fb46811f15c621a972aac037c4cf6bc7667d390f754	c0d2953261d8e6f7b017f3196e4bfcc28bb8861b3e9517a30327a50a5c1344c8	ALTA
287	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	6	\N	{"tipo": "VENTA", "fecha": "2026-06-12T11:52:12.044463-04:00", "cantidad": 1.00, "referencia": "a06a61bf-2f77-40eb-85b3-892a65c45274", "descripcion": "Salida automática por venta", "id_producto": 6, "id_sucursal": 1, "stock_nuevo": 75.00, "id_movimiento": 47, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 76.00}	::1	\N	c0d2953261d8e6f7b017f3196e4bfcc28bb8861b3e9517a30327a50a5c1344c8	56573b288d9d098c7e76eec89bbeb99bac7becbbf9b152624bd2e97f6ef60d8a	ALTA
288	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	a06a61bf-2f77-40eb-85b3-892a65c45274	\N	{"cantidad": 1.00, "id_venta": "a06a61bf-2f77-40eb-85b3-892a65c45274", "subtotal": 6.50, "created_at": "2026-06-12T11:52:12.044463-04:00", "id_detalle": 48, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	56573b288d9d098c7e76eec89bbeb99bac7becbbf9b152624bd2e97f6ef60d8a	58e0034457c1176c77f03724055b35d9abfc654c48356c7327487950ebfd9589	NORMAL
289	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 72.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T11:52:12.044463-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 71.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	58e0034457c1176c77f03724055b35d9abfc654c48356c7327487950ebfd9589	c39b4c4165841a5c25bd3ab96cdef580406d5381f6cfc0cc7dfd4579c5e15bdd	ALTA
290	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T11:52:12.044463-04:00", "cantidad": 1.00, "referencia": "a06a61bf-2f77-40eb-85b3-892a65c45274", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 71.00, "id_movimiento": 48, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 72.00}	::1	\N	c39b4c4165841a5c25bd3ab96cdef580406d5381f6cfc0cc7dfd4579c5e15bdd	873b1e62494107d418e9cfee5b5d0af2c7f3366c35a2082ca06931bdaa8cd060	ALTA
291	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	a06a61bf-2f77-40eb-85b3-892a65c45274	\N	{"cantidad": 1.00, "id_venta": "a06a61bf-2f77-40eb-85b3-892a65c45274", "subtotal": 5.00, "created_at": "2026-06-12T11:52:12.044463-04:00", "id_detalle": 49, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	873b1e62494107d418e9cfee5b5d0af2c7f3366c35a2082ca06931bdaa8cd060	f373fc43384a2eb2b5fe69fca979789eec06333e3e8959934b6c001b20a2c8b9	NORMAL
292	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T08:41:48.046703-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T11:52:12.044463-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	f373fc43384a2eb2b5fe69fca979789eec06333e3e8959934b6c001b20a2c8b9	5ad400e19eb23cc41787755fc2b71789b940d1644c7bc5e1ab54be017ba84f2f	ALTA
293	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T11:52:12.044463-04:00", "cantidad": 1.00, "referencia": "a06a61bf-2f77-40eb-85b3-892a65c45274", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 76.00, "id_movimiento": 49, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 77.00}	::1	\N	5ad400e19eb23cc41787755fc2b71789b940d1644c7bc5e1ab54be017ba84f2f	9819cbfa7b80df8024d51531ffa32de64d66314bf22006d2c08a1f350a9db90c	ALTA
294	2026-06-12 11:52:12.044463-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	a06a61bf-2f77-40eb-85b3-892a65c45274	{"fecha": "2026-06-12T11:52:12.044463-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a06a61bf-2f77-40eb-85b3-892a65c45274", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T11:52:12.044463-04:00", "id_cliente": null, "updated_at": "2026-06-12T11:52:12.044463-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T11:52:12.044463-04:00", "total": 21.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a06a61bf-2f77-40eb-85b3-892a65c45274", "impuesto": 2.80, "subtotal": 21.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T11:52:12.044463-04:00", "id_cliente": null, "updated_at": "2026-06-12T11:52:12.044463-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	9819cbfa7b80df8024d51531ffa32de64d66314bf22006d2c08a1f350a9db90c	d33d0dbe6b565a589785e3b7877526bcf9ac68fccd67574a4a2c3895110a832c	ALTA
295	2026-06-12 12:00:49.270609-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	be6144ad-0ffe-41e5-9996-55d2917b2f9d	\N	{"fecha": "2026-06-12T12:00:49.270609-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "be6144ad-0ffe-41e5-9996-55d2917b2f9d", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T12:00:49.270609-04:00", "id_cliente": null, "updated_at": "2026-06-12T12:00:49.270609-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	d33d0dbe6b565a589785e3b7877526bcf9ac68fccd67574a4a2c3895110a832c	202546baac9071e0fc4b3eb7ae59cfb46dde2643c2c82a843252234b690778cf	ALTA
296	2026-06-12 12:00:49.270609-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	be6144ad-0ffe-41e5-9996-55d2917b2f9d	\N	{"cantidad": 1.00, "id_venta": "be6144ad-0ffe-41e5-9996-55d2917b2f9d", "subtotal": 8.50, "created_at": "2026-06-12T12:00:49.270609-04:00", "id_detalle": 50, "id_producto": 1, "precio_unitario": 8.50}	::1	\N	202546baac9071e0fc4b3eb7ae59cfb46dde2643c2c82a843252234b690778cf	b52034c14fa74d1dcd401b19444861e68e505d0bbcd46aa0db1a7053f47a1dfe	NORMAL
297	2026-06-12 12:00:49.270609-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	1	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 1, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-12T12:00:49.270609-04:00", "id_producto": 1, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	b52034c14fa74d1dcd401b19444861e68e505d0bbcd46aa0db1a7053f47a1dfe	8037a059b7b5f0e03f1a3f706a92026060897aab4a379944ccd83566a9495a7d	ALTA
298	2026-06-12 12:00:49.270609-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	1	\N	{"tipo": "VENTA", "fecha": "2026-06-12T12:00:49.270609-04:00", "cantidad": 1.00, "referencia": "be6144ad-0ffe-41e5-9996-55d2917b2f9d", "descripcion": "Salida automática por venta", "id_producto": 1, "id_sucursal": 2, "stock_nuevo": 64.00, "id_movimiento": 50, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 65.00}	::1	\N	8037a059b7b5f0e03f1a3f706a92026060897aab4a379944ccd83566a9495a7d	137de161d1fec61e5cabdd5c4b7fc133956c39da6be2ecdbe7c096d18da96f4d	ALTA
299	2026-06-12 12:00:49.270609-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	be6144ad-0ffe-41e5-9996-55d2917b2f9d	\N	{"cantidad": 1.00, "id_venta": "be6144ad-0ffe-41e5-9996-55d2917b2f9d", "subtotal": 7.50, "created_at": "2026-06-12T12:00:49.270609-04:00", "id_detalle": 51, "id_producto": 2, "precio_unitario": 7.50}	::1	\N	137de161d1fec61e5cabdd5c4b7fc133956c39da6be2ecdbe7c096d18da96f4d	f1c20922c2479d8f319dd0c3adc50bd5351ddbc6ad1a4b9fce8b37b85cc933fa	NORMAL
300	2026-06-12 12:00:49.270609-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	2	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 2, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T12:00:49.270609-04:00", "id_producto": 2, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	f1c20922c2479d8f319dd0c3adc50bd5351ddbc6ad1a4b9fce8b37b85cc933fa	823719cd2809300fbfcae130e36f597cab2b0226d45d4767a3a112df8f5c08a8	ALTA
301	2026-06-12 12:00:49.270609-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	2	\N	{"tipo": "VENTA", "fecha": "2026-06-12T12:00:49.270609-04:00", "cantidad": 1.00, "referencia": "be6144ad-0ffe-41e5-9996-55d2917b2f9d", "descripcion": "Salida automática por venta", "id_producto": 2, "id_sucursal": 2, "stock_nuevo": 64.00, "id_movimiento": 51, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 65.00}	::1	\N	823719cd2809300fbfcae130e36f597cab2b0226d45d4767a3a112df8f5c08a8	79c376c10c1715fcb38757de761f6883639486d0deb09bfca66b46f181d36490	ALTA
302	2026-06-12 12:00:49.270609-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	be6144ad-0ffe-41e5-9996-55d2917b2f9d	{"fecha": "2026-06-12T12:00:49.270609-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "be6144ad-0ffe-41e5-9996-55d2917b2f9d", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T12:00:49.270609-04:00", "id_cliente": null, "updated_at": "2026-06-12T12:00:49.270609-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T12:00:49.270609-04:00", "total": 16.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "be6144ad-0ffe-41e5-9996-55d2917b2f9d", "impuesto": 2.08, "subtotal": 16.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T12:00:49.270609-04:00", "id_cliente": null, "updated_at": "2026-06-12T12:00:49.270609-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	79c376c10c1715fcb38757de761f6883639486d0deb09bfca66b46f181d36490	9cb99056ddaba10c7e9bb72ddd8504687d4250ca1c84ef49bd736210ea310d25	ALTA
303	2026-06-12 12:01:11.121774-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	acb21b3d-9a71-4c15-9951-86b3a17a79fb	\N	{"fecha": "2026-06-12T12:01:11.121774-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 5, "id_venta": "acb21b3d-9a71-4c15-9951-86b3a17a79fb", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T12:01:11.121774-04:00", "id_cliente": null, "updated_at": "2026-06-12T12:01:11.121774-04:00", "id_sucursal": 3, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	9cb99056ddaba10c7e9bb72ddd8504687d4250ca1c84ef49bd736210ea310d25	1350d3887d0092eb9a35e1935606d161efa3a846d7e90cc9d0ddee716b81c4b1	ALTA
304	2026-06-12 12:01:11.121774-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	acb21b3d-9a71-4c15-9951-86b3a17a79fb	\N	{"cantidad": 2.00, "id_venta": "acb21b3d-9a71-4c15-9951-86b3a17a79fb", "subtotal": 10.00, "created_at": "2026-06-12T12:01:11.121774-04:00", "id_detalle": 52, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	1350d3887d0092eb9a35e1935606d161efa3a846d7e90cc9d0ddee716b81c4b1	bf81ee559e4ea8880a0d151f21186b7e8b20391184aefa252094f4aa40111237	NORMAL
305	2026-06-12 12:01:11.121774-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 19, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T12:01:11.121774-04:00", "id_producto": 19, "id_sucursal": 3, "stock_actual": 68.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	bf81ee559e4ea8880a0d151f21186b7e8b20391184aefa252094f4aa40111237	2257a3face1519905bf09490aab643614fa847cc69b88fc03306ad91a33133c9	ALTA
306	2026-06-12 12:01:11.121774-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T12:01:11.121774-04:00", "cantidad": 2.00, "referencia": "acb21b3d-9a71-4c15-9951-86b3a17a79fb", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 3, "stock_nuevo": 68.00, "id_movimiento": 52, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 70.00}	::1	\N	2257a3face1519905bf09490aab643614fa847cc69b88fc03306ad91a33133c9	460b8a55c6225209c29d87076d0732f8d8ccccf40e100291fc9dd711fdecd7f1	ALTA
307	2026-06-12 12:01:11.121774-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	acb21b3d-9a71-4c15-9951-86b3a17a79fb	\N	{"cantidad": 1.00, "id_venta": "acb21b3d-9a71-4c15-9951-86b3a17a79fb", "subtotal": 0.70, "created_at": "2026-06-12T12:01:11.121774-04:00", "id_detalle": 53, "id_producto": 18, "precio_unitario": 0.70}	::1	\N	460b8a55c6225209c29d87076d0732f8d8ccccf40e100291fc9dd711fdecd7f1	011e9248a8960ecf71cefc192de46a56275cc170ad4372a5c2e8142d6499d269	NORMAL
308	2026-06-12 12:01:11.121774-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	18	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 18, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T12:01:11.121774-04:00", "id_producto": 18, "id_sucursal": 3, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	011e9248a8960ecf71cefc192de46a56275cc170ad4372a5c2e8142d6499d269	468805c57d46f24493dd0d887fdfeaaa04426abdbd133c30a92cd8c39b4684a2	ALTA
309	2026-06-12 12:01:11.121774-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	18	\N	{"tipo": "VENTA", "fecha": "2026-06-12T12:01:11.121774-04:00", "cantidad": 1.00, "referencia": "acb21b3d-9a71-4c15-9951-86b3a17a79fb", "descripcion": "Salida automática por venta", "id_producto": 18, "id_sucursal": 3, "stock_nuevo": 69.00, "id_movimiento": 53, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 70.00}	::1	\N	468805c57d46f24493dd0d887fdfeaaa04426abdbd133c30a92cd8c39b4684a2	23e94aa2b841b615012cbc059913bc4ff9c8d87bd7ba3a452cf140c94a21c2ea	ALTA
310	2026-06-12 12:01:11.121774-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	acb21b3d-9a71-4c15-9951-86b3a17a79fb	{"fecha": "2026-06-12T12:01:11.121774-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 5, "id_venta": "acb21b3d-9a71-4c15-9951-86b3a17a79fb", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T12:01:11.121774-04:00", "id_cliente": null, "updated_at": "2026-06-12T12:01:11.121774-04:00", "id_sucursal": 3, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T12:01:11.121774-04:00", "total": 10.70, "estado": "COMPLETADA", "id_caja": 5, "id_venta": "acb21b3d-9a71-4c15-9951-86b3a17a79fb", "impuesto": 1.39, "subtotal": 10.70, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T12:01:11.121774-04:00", "id_cliente": null, "updated_at": "2026-06-12T12:01:11.121774-04:00", "id_sucursal": 3, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	23e94aa2b841b615012cbc059913bc4ff9c8d87bd7ba3a452cf140c94a21c2ea	6234344951f35b1d15b3a585dbd369521f61f75654a3296babd5fecadde1aa11	ALTA
311	2026-06-12 12:07:18.11714-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-11T19:21:57.627451-04:00", "id_sucursal": 1, "last_login_at": "2026-06-11T19:21:57.627451-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T12:07:18.11714-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T12:07:18.11714-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	6234344951f35b1d15b3a585dbd369521f61f75654a3296babd5fecadde1aa11	568e5985c9d22c2192016eff6e5911245dc3ce9ec3bffe5b695bf8210ad22286	ALTA
312	2026-06-12 12:09:21.873524-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	fc2936a6-570a-4f7d-82ef-74c3ece132eb	\N	{"fecha": "2026-06-12T12:09:21.873524-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "fc2936a6-570a-4f7d-82ef-74c3ece132eb", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T12:09:21.873524-04:00", "id_cliente": null, "updated_at": "2026-06-12T12:09:21.873524-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	568e5985c9d22c2192016eff6e5911245dc3ce9ec3bffe5b695bf8210ad22286	4b77fbc3ab74f8dc60825647cba174dd9f0806e246bd9d26f03ffe65940fb0ed	ALTA
313	2026-06-12 12:09:21.873524-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	fc2936a6-570a-4f7d-82ef-74c3ece132eb	\N	{"cantidad": 1.00, "id_venta": "fc2936a6-570a-4f7d-82ef-74c3ece132eb", "subtotal": 16.00, "created_at": "2026-06-12T12:09:21.873524-04:00", "id_detalle": 54, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	4b77fbc3ab74f8dc60825647cba174dd9f0806e246bd9d26f03ffe65940fb0ed	9b3fbe48b212e6af61bdec36d4fcdcdbe6d81d0753f6d357c1d4bb3b5cfdd7e1	NORMAL
314	2026-06-12 12:09:21.873524-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T11:52:01.454654-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T12:09:21.873524-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 75.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	9b3fbe48b212e6af61bdec36d4fcdcdbe6d81d0753f6d357c1d4bb3b5cfdd7e1	54d9f63919fc543d8dffdaaf8012719c5050ca83b6157f2592872e53147186ea	ALTA
315	2026-06-12 12:09:21.873524-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T12:09:21.873524-04:00", "cantidad": 1.00, "referencia": "fc2936a6-570a-4f7d-82ef-74c3ece132eb", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 75.00, "id_movimiento": 54, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 76.00}	::1	\N	54d9f63919fc543d8dffdaaf8012719c5050ca83b6157f2592872e53147186ea	8c544aba3897ab31a34fe31624d2e00091cc8bd64479465e616704ba3dbe7995	ALTA
316	2026-06-12 12:09:21.873524-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	fc2936a6-570a-4f7d-82ef-74c3ece132eb	\N	{"cantidad": 1.00, "id_venta": "fc2936a6-570a-4f7d-82ef-74c3ece132eb", "subtotal": 6.50, "created_at": "2026-06-12T12:09:21.873524-04:00", "id_detalle": 55, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	8c544aba3897ab31a34fe31624d2e00091cc8bd64479465e616704ba3dbe7995	e16eb98f62d88e9cbf8d3627191e6e7fecaa99a875e894177a0314f3437b2724	NORMAL
317	2026-06-12 12:09:21.873524-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T11:52:12.044463-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 71.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T12:09:21.873524-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e16eb98f62d88e9cbf8d3627191e6e7fecaa99a875e894177a0314f3437b2724	69a35f589dad13ec655bd9504cda867448ac6143e1905580abf871d645b65e5d	ALTA
318	2026-06-12 12:09:21.873524-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T12:09:21.873524-04:00", "cantidad": 1.00, "referencia": "fc2936a6-570a-4f7d-82ef-74c3ece132eb", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 70.00, "id_movimiento": 55, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 71.00}	::1	\N	69a35f589dad13ec655bd9504cda867448ac6143e1905580abf871d645b65e5d	4d5276f48bb7117d9d9783b1d2938014e00c8f025cff18af897556ce2f335927	ALTA
319	2026-06-12 12:09:21.873524-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	fc2936a6-570a-4f7d-82ef-74c3ece132eb	{"fecha": "2026-06-12T12:09:21.873524-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "fc2936a6-570a-4f7d-82ef-74c3ece132eb", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T12:09:21.873524-04:00", "id_cliente": null, "updated_at": "2026-06-12T12:09:21.873524-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T12:09:21.873524-04:00", "total": 22.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "fc2936a6-570a-4f7d-82ef-74c3ece132eb", "impuesto": 2.93, "subtotal": 22.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T12:09:21.873524-04:00", "id_cliente": null, "updated_at": "2026-06-12T12:09:21.873524-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	4d5276f48bb7117d9d9783b1d2938014e00c8f025cff18af897556ce2f335927	bb95c2eadfa2dcacf77c60bdddc52611ac5f0181b32ff5133d8738bac6f084fd	ALTA
320	2026-06-12 13:34:54.670455-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	958a1ed8-8938-4d24-9dc2-9c65a69454f1	\N	{"fecha": "2026-06-12T13:34:54.670455-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "958a1ed8-8938-4d24-9dc2-9c65a69454f1", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T13:34:54.670455-04:00", "id_cliente": null, "updated_at": "2026-06-12T13:34:54.670455-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	bb95c2eadfa2dcacf77c60bdddc52611ac5f0181b32ff5133d8738bac6f084fd	352581b89febb177ccb1834effc01c358765b8ebaa1ddede8816f3f97a48c0bc	ALTA
321	2026-06-12 13:34:54.670455-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	958a1ed8-8938-4d24-9dc2-9c65a69454f1	\N	{"cantidad": 1.00, "id_venta": "958a1ed8-8938-4d24-9dc2-9c65a69454f1", "subtotal": 6.50, "created_at": "2026-06-12T13:34:54.670455-04:00", "id_detalle": 56, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	352581b89febb177ccb1834effc01c358765b8ebaa1ddede8816f3f97a48c0bc	9576ad6c5f7993a99e63636aedf00c1500ac8775cbb8e6e057d5c556b1a95b85	NORMAL
322	2026-06-12 13:34:54.670455-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T12:09:21.873524-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T13:34:54.670455-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	9576ad6c5f7993a99e63636aedf00c1500ac8775cbb8e6e057d5c556b1a95b85	f1f04fa183601d3db41474378f83c05f1aff312040506496f502dad3d29743a8	ALTA
323	2026-06-12 13:34:54.670455-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T13:34:54.670455-04:00", "cantidad": 1.00, "referencia": "958a1ed8-8938-4d24-9dc2-9c65a69454f1", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 69.00, "id_movimiento": 56, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 70.00}	::1	\N	f1f04fa183601d3db41474378f83c05f1aff312040506496f502dad3d29743a8	54d4726956f4cc8b3098fb27dd744cfd20d2b36c6d55b9bdc6e6cf4221140bc9	ALTA
324	2026-06-12 13:34:54.670455-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	958a1ed8-8938-4d24-9dc2-9c65a69454f1	{"fecha": "2026-06-12T13:34:54.670455-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "958a1ed8-8938-4d24-9dc2-9c65a69454f1", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T13:34:54.670455-04:00", "id_cliente": null, "updated_at": "2026-06-12T13:34:54.670455-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T13:34:54.670455-04:00", "total": 6.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "958a1ed8-8938-4d24-9dc2-9c65a69454f1", "impuesto": 0.85, "subtotal": 6.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T13:34:54.670455-04:00", "id_cliente": null, "updated_at": "2026-06-12T13:34:54.670455-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	54d4726956f4cc8b3098fb27dd744cfd20d2b36c6d55b9bdc6e6cf4221140bc9	9a5199177d7285bf2ab967750b272364616664ea02d93b2082cd4c62b7b44915	ALTA
325	2026-06-12 14:03:30.795702-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	b1d200ea-36b5-424a-ae73-7df8e0e19743	\N	{"fecha": "2026-06-12T14:03:30.795702-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "b1d200ea-36b5-424a-ae73-7df8e0e19743", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:03:30.795702-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:03:30.795702-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	9a5199177d7285bf2ab967750b272364616664ea02d93b2082cd4c62b7b44915	20570498b6dfb571160add23b6bd97a8e7bb7e25af267a490532b79cd27ab961	ALTA
326	2026-06-12 14:03:30.795702-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	b1d200ea-36b5-424a-ae73-7df8e0e19743	\N	{"cantidad": 1.00, "id_venta": "b1d200ea-36b5-424a-ae73-7df8e0e19743", "subtotal": 6.50, "created_at": "2026-06-12T14:03:30.795702-04:00", "id_detalle": 57, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	20570498b6dfb571160add23b6bd97a8e7bb7e25af267a490532b79cd27ab961	e099033bcd3695ef506c71116fbcf4d141e5e977b85929755c7f943b9aa2e86c	NORMAL
327	2026-06-12 14:03:30.795702-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T13:34:54.670455-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:03:30.795702-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 68.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e099033bcd3695ef506c71116fbcf4d141e5e977b85929755c7f943b9aa2e86c	a8ac53c42883d52b852806cd6c3414088f2db3f83d709bd683fb6c1e4a91418e	ALTA
328	2026-06-12 14:03:30.795702-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T14:03:30.795702-04:00", "cantidad": 1.00, "referencia": "b1d200ea-36b5-424a-ae73-7df8e0e19743", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 68.00, "id_movimiento": 57, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 69.00}	::1	\N	a8ac53c42883d52b852806cd6c3414088f2db3f83d709bd683fb6c1e4a91418e	3b80e1dceac7aff281a6c765862baeb689e49e23b0192cd69401754a2468a22f	ALTA
329	2026-06-12 14:03:30.795702-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	b1d200ea-36b5-424a-ae73-7df8e0e19743	\N	{"cantidad": 1.00, "id_venta": "b1d200ea-36b5-424a-ae73-7df8e0e19743", "subtotal": 16.00, "created_at": "2026-06-12T14:03:30.795702-04:00", "id_detalle": 58, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	3b80e1dceac7aff281a6c765862baeb689e49e23b0192cd69401754a2468a22f	d552300d5403c6f029b7bca4dc634e9cbf3e1eca6c3b3255a89786b86d5002be	NORMAL
330	2026-06-12 14:03:30.795702-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T12:09:21.873524-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 75.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T14:03:30.795702-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 74.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	d552300d5403c6f029b7bca4dc634e9cbf3e1eca6c3b3255a89786b86d5002be	c57161bd2d277f816e1d756db6e3646bbfc437784ead044bf4e7f82cc9629111	ALTA
331	2026-06-12 14:03:30.795702-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T14:03:30.795702-04:00", "cantidad": 1.00, "referencia": "b1d200ea-36b5-424a-ae73-7df8e0e19743", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 74.00, "id_movimiento": 58, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 75.00}	::1	\N	c57161bd2d277f816e1d756db6e3646bbfc437784ead044bf4e7f82cc9629111	78b2348dff35e8ab40aa3cae1c97bcfbf750054600f79813427bddec411e17a4	ALTA
332	2026-06-12 14:03:30.795702-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	b1d200ea-36b5-424a-ae73-7df8e0e19743	{"fecha": "2026-06-12T14:03:30.795702-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "b1d200ea-36b5-424a-ae73-7df8e0e19743", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:03:30.795702-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:03:30.795702-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T14:03:30.795702-04:00", "total": 22.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "b1d200ea-36b5-424a-ae73-7df8e0e19743", "impuesto": 2.93, "subtotal": 22.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:03:30.795702-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:03:30.795702-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	78b2348dff35e8ab40aa3cae1c97bcfbf750054600f79813427bddec411e17a4	b9684770b60ed210e3b0e1de4316577cacf9d3770e2264d8c65111c8bb88a08e	ALTA
333	2026-06-12 14:44:01.375199-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	a2422e01-25dc-40a0-946c-d89073819d60	\N	{"fecha": "2026-06-12T14:44:01.375199-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a2422e01-25dc-40a0-946c-d89073819d60", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:44:01.375199-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:44:01.375199-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	b9684770b60ed210e3b0e1de4316577cacf9d3770e2264d8c65111c8bb88a08e	a9f0fd470149e32de62a6339ab47f41209740c6d9534d447f542a51e54fac1ca	ALTA
334	2026-06-12 14:44:01.375199-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	a2422e01-25dc-40a0-946c-d89073819d60	\N	{"cantidad": 1.00, "id_venta": "a2422e01-25dc-40a0-946c-d89073819d60", "subtotal": 5.00, "created_at": "2026-06-12T14:44:01.375199-04:00", "id_detalle": 59, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	a9f0fd470149e32de62a6339ab47f41209740c6d9534d447f542a51e54fac1ca	13167113b4048ae9d11f24a7fd28c5fefca34785ba0bb05f2309351d95eb2453	NORMAL
335	2026-06-12 14:44:01.375199-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T11:52:12.044463-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:44:01.375199-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 75.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	13167113b4048ae9d11f24a7fd28c5fefca34785ba0bb05f2309351d95eb2453	9110d54f69f989f2476cc8e30b3a4ef83f0854209ce720f82c3987facccf31bd	ALTA
336	2026-06-12 14:44:01.375199-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T14:44:01.375199-04:00", "cantidad": 1.00, "referencia": "a2422e01-25dc-40a0-946c-d89073819d60", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 75.00, "id_movimiento": 59, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 76.00}	::1	\N	9110d54f69f989f2476cc8e30b3a4ef83f0854209ce720f82c3987facccf31bd	2ac76130998034c41533ba18f6de7f423fa48f6f22b53feeb05d039b8a2a76de	ALTA
337	2026-06-12 14:44:01.375199-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	a2422e01-25dc-40a0-946c-d89073819d60	\N	{"cantidad": 1.00, "id_venta": "a2422e01-25dc-40a0-946c-d89073819d60", "subtotal": 6.50, "created_at": "2026-06-12T14:44:01.375199-04:00", "id_detalle": 60, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	2ac76130998034c41533ba18f6de7f423fa48f6f22b53feeb05d039b8a2a76de	d54cfc34282a8b420455afe01279b7344365289686efb4d85b37efeb7c7e16b1	NORMAL
338	2026-06-12 14:44:01.375199-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:03:30.795702-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 68.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:44:01.375199-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 67.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	d54cfc34282a8b420455afe01279b7344365289686efb4d85b37efeb7c7e16b1	87fd67343ed39f986b14c45f27bc5e1c3e0cc61ecf8d5ab54f28b6113c44acc8	ALTA
339	2026-06-12 14:44:01.375199-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T14:44:01.375199-04:00", "cantidad": 1.00, "referencia": "a2422e01-25dc-40a0-946c-d89073819d60", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 67.00, "id_movimiento": 60, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 68.00}	::1	\N	87fd67343ed39f986b14c45f27bc5e1c3e0cc61ecf8d5ab54f28b6113c44acc8	ea7b917fde1a13112e7582aa101d5097493f38a988f4699cef976b95393c8095	ALTA
340	2026-06-12 14:44:01.375199-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	a2422e01-25dc-40a0-946c-d89073819d60	{"fecha": "2026-06-12T14:44:01.375199-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a2422e01-25dc-40a0-946c-d89073819d60", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:44:01.375199-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:44:01.375199-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T14:44:01.375199-04:00", "total": 11.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a2422e01-25dc-40a0-946c-d89073819d60", "impuesto": 1.50, "subtotal": 11.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:44:01.375199-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:44:01.375199-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	ea7b917fde1a13112e7582aa101d5097493f38a988f4699cef976b95393c8095	b10310237588048b78c9afce516cb957cd038349f4fbdb780521ddb0415dfe6c	ALTA
341	2026-06-12 14:48:40.146174-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	be6bdaa7-9cbc-4daa-97e7-a10cc60876e7	\N	{"fecha": "2026-06-12T14:48:40.146174-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "be6bdaa7-9cbc-4daa-97e7-a10cc60876e7", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:48:40.146174-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:48:40.146174-04:00", "id_sucursal": 1, "metodo_pago": "TRANSFERENCIA", "observacion": null}	::1	\N	b10310237588048b78c9afce516cb957cd038349f4fbdb780521ddb0415dfe6c	7501e1cb9a73bc950df9b34ccaaab816ed7caf015ed9627dc3abe0aba5bfa051	ALTA
342	2026-06-12 14:48:40.146174-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	be6bdaa7-9cbc-4daa-97e7-a10cc60876e7	\N	{"cantidad": 1.00, "id_venta": "be6bdaa7-9cbc-4daa-97e7-a10cc60876e7", "subtotal": 16.00, "created_at": "2026-06-12T14:48:40.146174-04:00", "id_detalle": 61, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	7501e1cb9a73bc950df9b34ccaaab816ed7caf015ed9627dc3abe0aba5bfa051	d54e2b7d366c8c5e68f79ce2a1d904317f98abb75ff9080fccd624d61cc83a46	NORMAL
343	2026-06-12 14:48:40.146174-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T14:03:30.795702-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 74.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T14:48:40.146174-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 73.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	d54e2b7d366c8c5e68f79ce2a1d904317f98abb75ff9080fccd624d61cc83a46	a940de8a5afc6b246b587e3a8ebbf476c1c4c2387412ef890bda3c38715f80d4	ALTA
344	2026-06-12 14:48:40.146174-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T14:48:40.146174-04:00", "cantidad": 1.00, "referencia": "be6bdaa7-9cbc-4daa-97e7-a10cc60876e7", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 73.00, "id_movimiento": 61, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 74.00}	::1	\N	a940de8a5afc6b246b587e3a8ebbf476c1c4c2387412ef890bda3c38715f80d4	c817d637546815fea6bd5dd41966d8ce277c1c0e8317efa1cba164469412efe6	ALTA
345	2026-06-12 14:48:40.146174-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	be6bdaa7-9cbc-4daa-97e7-a10cc60876e7	\N	{"cantidad": 1.00, "id_venta": "be6bdaa7-9cbc-4daa-97e7-a10cc60876e7", "subtotal": 6.50, "created_at": "2026-06-12T14:48:40.146174-04:00", "id_detalle": 62, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	c817d637546815fea6bd5dd41966d8ce277c1c0e8317efa1cba164469412efe6	e00b5ac6a8eab4972c08480cb12a8ed0dff57c29458bfc4634ca7d222f087df8	NORMAL
346	2026-06-12 14:48:40.146174-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:44:01.375199-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 67.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:48:40.146174-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 66.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e00b5ac6a8eab4972c08480cb12a8ed0dff57c29458bfc4634ca7d222f087df8	ab8b31a13f667ea36b2e1fe106b037b4e2564dd0413c259c11a2e117fef1b952	ALTA
347	2026-06-12 14:48:40.146174-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T14:48:40.146174-04:00", "cantidad": 1.00, "referencia": "be6bdaa7-9cbc-4daa-97e7-a10cc60876e7", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 66.00, "id_movimiento": 62, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 67.00}	::1	\N	ab8b31a13f667ea36b2e1fe106b037b4e2564dd0413c259c11a2e117fef1b952	c498426c20ad5524ce8a78d8d0864dce839bd85e37ce69ae538178e5e05b4422	ALTA
348	2026-06-12 14:48:40.146174-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	be6bdaa7-9cbc-4daa-97e7-a10cc60876e7	{"fecha": "2026-06-12T14:48:40.146174-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "be6bdaa7-9cbc-4daa-97e7-a10cc60876e7", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:48:40.146174-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:48:40.146174-04:00", "id_sucursal": 1, "metodo_pago": "TRANSFERENCIA", "observacion": null}	{"fecha": "2026-06-12T14:48:40.146174-04:00", "total": 22.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "be6bdaa7-9cbc-4daa-97e7-a10cc60876e7", "impuesto": 2.93, "subtotal": 22.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:48:40.146174-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:48:40.146174-04:00", "id_sucursal": 1, "metodo_pago": "TRANSFERENCIA", "observacion": null}	::1	\N	c498426c20ad5524ce8a78d8d0864dce839bd85e37ce69ae538178e5e05b4422	a8656ee6e100e25d52cbf0e2fcd43d78e4ce0de60128883eda16be6480145c2a	ALTA
349	2026-06-12 14:59:05.722915-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	046f8ab4-4297-4e05-9fec-de2f18c6c350	\N	{"fecha": "2026-06-12T14:59:05.722915-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "046f8ab4-4297-4e05-9fec-de2f18c6c350", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:59:05.722915-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:59:05.722915-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	a8656ee6e100e25d52cbf0e2fcd43d78e4ce0de60128883eda16be6480145c2a	105c0d8f1f73265fba38a7b9b7d82c435dda352460b3b98de07c4cf0b31c9e2b	ALTA
350	2026-06-12 14:59:05.722915-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	046f8ab4-4297-4e05-9fec-de2f18c6c350	\N	{"cantidad": 1.00, "id_venta": "046f8ab4-4297-4e05-9fec-de2f18c6c350", "subtotal": 6.50, "created_at": "2026-06-12T14:59:05.722915-04:00", "id_detalle": 63, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	105c0d8f1f73265fba38a7b9b7d82c435dda352460b3b98de07c4cf0b31c9e2b	bdcdec903fbed3b7be3f28a44049bcb6c9a9da9798e9d16532023405afdfbd43	NORMAL
351	2026-06-12 14:59:05.722915-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:48:40.146174-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 66.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:59:05.722915-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	bdcdec903fbed3b7be3f28a44049bcb6c9a9da9798e9d16532023405afdfbd43	407c4663d594eefa24eaca344e4a32dd222c94e88dc628cb05dc794e40854a52	ALTA
352	2026-06-12 14:59:05.722915-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T14:59:05.722915-04:00", "cantidad": 1.00, "referencia": "046f8ab4-4297-4e05-9fec-de2f18c6c350", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 65.00, "id_movimiento": 63, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 66.00}	::1	\N	407c4663d594eefa24eaca344e4a32dd222c94e88dc628cb05dc794e40854a52	02f7ec164f63800010120789e85046cc7bf6e06bc6e5ccd74eda9d589bbb1dcd	ALTA
353	2026-06-12 14:59:05.722915-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	046f8ab4-4297-4e05-9fec-de2f18c6c350	\N	{"cantidad": 1.00, "id_venta": "046f8ab4-4297-4e05-9fec-de2f18c6c350", "subtotal": 5.00, "created_at": "2026-06-12T14:59:05.722915-04:00", "id_detalle": 64, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	02f7ec164f63800010120789e85046cc7bf6e06bc6e5ccd74eda9d589bbb1dcd	c1a1a41da0c2479fecb41df2064208604907c3ce0462610ecfe5267c489e9842	NORMAL
354	2026-06-12 14:59:05.722915-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:44:01.375199-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 75.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:59:05.722915-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 74.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	c1a1a41da0c2479fecb41df2064208604907c3ce0462610ecfe5267c489e9842	4ffcfce299d824da3bd3fa96933f56bc2c49154e765991cb6f1097161d5c1e42	ALTA
355	2026-06-12 14:59:05.722915-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T14:59:05.722915-04:00", "cantidad": 1.00, "referencia": "046f8ab4-4297-4e05-9fec-de2f18c6c350", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 74.00, "id_movimiento": 64, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 75.00}	::1	\N	4ffcfce299d824da3bd3fa96933f56bc2c49154e765991cb6f1097161d5c1e42	b17528845e12ff288d2be10824aca774825430853bdebc6a75ebef5b36299814	ALTA
356	2026-06-12 14:59:05.722915-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	046f8ab4-4297-4e05-9fec-de2f18c6c350	{"fecha": "2026-06-12T14:59:05.722915-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "046f8ab4-4297-4e05-9fec-de2f18c6c350", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:59:05.722915-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:59:05.722915-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T14:59:05.722915-04:00", "total": 11.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "046f8ab4-4297-4e05-9fec-de2f18c6c350", "impuesto": 1.50, "subtotal": 11.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T14:59:05.722915-04:00", "id_cliente": null, "updated_at": "2026-06-12T14:59:05.722915-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	b17528845e12ff288d2be10824aca774825430853bdebc6a75ebef5b36299814	314ad8b7d5b3f40c1baa48f240dae5be3d7815cdc15bb3a56105488539851cc4	ALTA
357	2026-06-12 15:10:31.963028-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	73eceae4-826e-45f6-b989-ab2c7684686e	\N	{"fecha": "2026-06-12T15:10:31.963028-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "73eceae4-826e-45f6-b989-ab2c7684686e", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T15:10:31.963028-04:00", "id_cliente": null, "updated_at": "2026-06-12T15:10:31.963028-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	314ad8b7d5b3f40c1baa48f240dae5be3d7815cdc15bb3a56105488539851cc4	fd1c964958804096c33b6e3f6833fba00f05be3d05e4aa951c390521d0ebdb7f	ALTA
358	2026-06-12 15:10:31.963028-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	73eceae4-826e-45f6-b989-ab2c7684686e	\N	{"cantidad": 3.00, "id_venta": "73eceae4-826e-45f6-b989-ab2c7684686e", "subtotal": 30.00, "created_at": "2026-06-12T15:10:31.963028-04:00", "id_detalle": 65, "id_producto": 6, "precio_unitario": 10.00}	::1	\N	fd1c964958804096c33b6e3f6833fba00f05be3d05e4aa951c390521d0ebdb7f	7b1027d5ed2626edc79349517e5f59943fdf1b0504a15aaac13508d860264ac6	NORMAL
359	2026-06-12 15:10:31.963028-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	6	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T11:52:12.044463-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 75.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T15:10:31.963028-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 72.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	7b1027d5ed2626edc79349517e5f59943fdf1b0504a15aaac13508d860264ac6	14620bbe280dab415ebb0ecc98aff1961a47f1d82519eb8e1547857b72217ad6	ALTA
360	2026-06-12 15:10:31.963028-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	6	\N	{"tipo": "VENTA", "fecha": "2026-06-12T15:10:31.963028-04:00", "cantidad": 3.00, "referencia": "73eceae4-826e-45f6-b989-ab2c7684686e", "descripcion": "Salida automática por venta", "id_producto": 6, "id_sucursal": 1, "stock_nuevo": 72.00, "id_movimiento": 65, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 75.00}	::1	\N	14620bbe280dab415ebb0ecc98aff1961a47f1d82519eb8e1547857b72217ad6	9b06ca5f5e7df7bf8d1af8a6e2979d0297616bdcd38958b9783ad3ef2853ff4b	ALTA
361	2026-06-12 15:10:31.963028-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	73eceae4-826e-45f6-b989-ab2c7684686e	\N	{"cantidad": 2.00, "id_venta": "73eceae4-826e-45f6-b989-ab2c7684686e", "subtotal": 32.00, "created_at": "2026-06-12T15:10:31.963028-04:00", "id_detalle": 66, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	9b06ca5f5e7df7bf8d1af8a6e2979d0297616bdcd38958b9783ad3ef2853ff4b	74b23c57fed4b84fda198ec77f0afd542b35503a7cd85c0b4ac1497f78928f4f	NORMAL
362	2026-06-12 15:10:31.963028-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T14:48:40.146174-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 73.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T15:10:31.963028-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 71.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	74b23c57fed4b84fda198ec77f0afd542b35503a7cd85c0b4ac1497f78928f4f	7d20d45dc78a9690d68e183b560e2dabe19c4bbb75c83fedbaa19d11c1170acb	ALTA
363	2026-06-12 15:10:31.963028-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T15:10:31.963028-04:00", "cantidad": 2.00, "referencia": "73eceae4-826e-45f6-b989-ab2c7684686e", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 71.00, "id_movimiento": 66, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 73.00}	::1	\N	7d20d45dc78a9690d68e183b560e2dabe19c4bbb75c83fedbaa19d11c1170acb	0568003a6643d8cd337b0dc6de2a3c7a15e014bb97e8bd851a1bd135e68894a5	ALTA
364	2026-06-12 15:10:31.963028-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	73eceae4-826e-45f6-b989-ab2c7684686e	{"fecha": "2026-06-12T15:10:31.963028-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "73eceae4-826e-45f6-b989-ab2c7684686e", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T15:10:31.963028-04:00", "id_cliente": null, "updated_at": "2026-06-12T15:10:31.963028-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T15:10:31.963028-04:00", "total": 62.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "73eceae4-826e-45f6-b989-ab2c7684686e", "impuesto": 8.06, "subtotal": 62.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T15:10:31.963028-04:00", "id_cliente": null, "updated_at": "2026-06-12T15:10:31.963028-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	0568003a6643d8cd337b0dc6de2a3c7a15e014bb97e8bd851a1bd135e68894a5	b2602791c5b09b70e6ecae84f7b49fa0dfe335a2f88fa94e9bed2ee9c00f84af	ALTA
365	2026-06-12 15:22:37.94519-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T10:59:41.212714-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T10:59:41.212714-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T15:22:37.94519-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T15:22:37.94519-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	b2602791c5b09b70e6ecae84f7b49fa0dfe335a2f88fa94e9bed2ee9c00f84af	d2cdcd53d32a42e70dbe0868416d6b2cf2605130115051be38f693bb643b2590	ALTA
366	2026-06-12 15:23:01.325518-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	faf57763-4fc6-4fbc-9f3a-d3827b24f8c6	\N	{"fecha": "2026-06-12T15:23:01.325518-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "faf57763-4fc6-4fbc-9f3a-d3827b24f8c6", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T15:23:01.325518-04:00", "id_cliente": null, "updated_at": "2026-06-12T15:23:01.325518-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	d2cdcd53d32a42e70dbe0868416d6b2cf2605130115051be38f693bb643b2590	82b5db029e2b1a08ad6ee8fd4b7840ca39cfb9bc675e35bc1c8552d4d1020cf4	ALTA
367	2026-06-12 15:23:01.325518-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	faf57763-4fc6-4fbc-9f3a-d3827b24f8c6	\N	{"cantidad": 1.00, "id_venta": "faf57763-4fc6-4fbc-9f3a-d3827b24f8c6", "subtotal": 6.50, "created_at": "2026-06-12T15:23:01.325518-04:00", "id_detalle": 67, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	82b5db029e2b1a08ad6ee8fd4b7840ca39cfb9bc675e35bc1c8552d4d1020cf4	7f6ac8741478d8fc865a532333ff45f28d5e2bd64a9e1c0b4b034b466e46a0fc	NORMAL
368	2026-06-12 15:23:01.325518-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:59:05.722915-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T15:23:01.325518-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	7f6ac8741478d8fc865a532333ff45f28d5e2bd64a9e1c0b4b034b466e46a0fc	529b68b806a951d3fb0b473503df7213ec7b00ecf4fd519c07d8276048b6c2f8	ALTA
369	2026-06-12 15:23:01.325518-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T15:23:01.325518-04:00", "cantidad": 1.00, "referencia": "faf57763-4fc6-4fbc-9f3a-d3827b24f8c6", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 64.00, "id_movimiento": 67, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 65.00}	::1	\N	529b68b806a951d3fb0b473503df7213ec7b00ecf4fd519c07d8276048b6c2f8	2d67c18c09d7bd9a21332d149d904c5389b647b15ef70304f9ebf1df79ab41a2	ALTA
370	2026-06-12 15:23:01.325518-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	faf57763-4fc6-4fbc-9f3a-d3827b24f8c6	\N	{"cantidad": 1.00, "id_venta": "faf57763-4fc6-4fbc-9f3a-d3827b24f8c6", "subtotal": 5.00, "created_at": "2026-06-12T15:23:01.325518-04:00", "id_detalle": 68, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	2d67c18c09d7bd9a21332d149d904c5389b647b15ef70304f9ebf1df79ab41a2	6a6f6def025af747ea8af05f24b2ab6b03d1eb9000f7f75f4774d72aeb8ca3c9	NORMAL
371	2026-06-12 15:23:01.325518-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T14:59:05.722915-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 74.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T15:23:01.325518-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 73.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	6a6f6def025af747ea8af05f24b2ab6b03d1eb9000f7f75f4774d72aeb8ca3c9	a687e698b754cc8b368dcae6e93ed05e89e2573fd3d845567ca5d08acbf0c06d	ALTA
372	2026-06-12 15:23:01.325518-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T15:23:01.325518-04:00", "cantidad": 1.00, "referencia": "faf57763-4fc6-4fbc-9f3a-d3827b24f8c6", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 73.00, "id_movimiento": 68, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 74.00}	::1	\N	a687e698b754cc8b368dcae6e93ed05e89e2573fd3d845567ca5d08acbf0c06d	58b6e7d648177bc3a4ff4bbff44a2fd31fa70faf4c75877a86d636ea61fc676f	ALTA
373	2026-06-12 15:23:01.325518-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	faf57763-4fc6-4fbc-9f3a-d3827b24f8c6	{"fecha": "2026-06-12T15:23:01.325518-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "faf57763-4fc6-4fbc-9f3a-d3827b24f8c6", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T15:23:01.325518-04:00", "id_cliente": null, "updated_at": "2026-06-12T15:23:01.325518-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T15:23:01.325518-04:00", "total": 11.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "faf57763-4fc6-4fbc-9f3a-d3827b24f8c6", "impuesto": 1.50, "subtotal": 11.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T15:23:01.325518-04:00", "id_cliente": null, "updated_at": "2026-06-12T15:23:01.325518-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	58b6e7d648177bc3a4ff4bbff44a2fd31fa70faf4c75877a86d636ea61fc676f	b523e06aa9851deae0e31fa3a22cc1a4c103890414ce47ca63604795e9ea7321	ALTA
374	2026-06-12 16:25:15.888115-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T15:22:37.94519-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T15:22:37.94519-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T16:25:15.888115-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T16:25:15.888115-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	b523e06aa9851deae0e31fa3a22cc1a4c103890414ce47ca63604795e9ea7321	a52d2815c530e0ec92d39835a47c2663813bca6c468bf85de3a235bf769e8054	ALTA
375	2026-06-12 16:26:00.661065-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	220bcdac-89f8-4e8b-b911-75f9bbabe9ff	{"activo": true, "id_rol": 2, "username": "gerente", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "220bcdac-89f8-4e8b-b911-75f9bbabe9ff", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": null, "last_login_at": null, "bloqueado_hasta": null, "nombre_completo": "Gerente General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 2, "username": "gerente", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "220bcdac-89f8-4e8b-b911-75f9bbabe9ff", "updated_at": "2026-06-12T16:26:00.661065-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T16:26:00.661065-04:00", "bloqueado_hasta": null, "nombre_completo": "Gerente General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	a52d2815c530e0ec92d39835a47c2663813bca6c468bf85de3a235bf769e8054	3c74afa581120a0c52e40fdf8419e6beb73f5bcbda640fca550779d4bdcf5da5	ALTA
376	2026-06-12 16:26:26.814317-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	8288ec0e-3c6d-43ba-8bee-765a8419883e	{"activo": true, "id_rol": 3, "username": "auditor", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8288ec0e-3c6d-43ba-8bee-765a8419883e", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": null, "last_login_at": null, "bloqueado_hasta": null, "nombre_completo": "Auditor de Seguridad Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 3, "username": "auditor", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8288ec0e-3c6d-43ba-8bee-765a8419883e", "updated_at": "2026-06-12T16:26:26.814317-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T16:26:26.814317-04:00", "bloqueado_hasta": null, "nombre_completo": "Auditor de Seguridad Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	3c74afa581120a0c52e40fdf8419e6beb73f5bcbda640fca550779d4bdcf5da5	c8f4f774d9f71da7cb30ebae5087de741d4584da74cac22ec432831ff0b291ae	ALTA
377	2026-06-12 16:27:04.674925-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T12:07:18.11714-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T12:07:18.11714-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T16:27:04.674925-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T16:27:04.674925-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	c8f4f774d9f71da7cb30ebae5087de741d4584da74cac22ec432831ff0b291ae	7a1796249103f4fe986173572bb8a0b9332ecad8e8cf21cff5f11441cf629a44	ALTA
378	2026-06-12 16:27:38.061378-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	8bb51c66-7b65-4b6e-8412-e548133f3e4a	{"activo": true, "id_rol": 4, "username": "cajero_sur", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": 2, "last_login_at": null, "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_sur", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-12T16:27:38.061378-04:00", "id_sucursal": 2, "last_login_at": "2026-06-12T16:27:38.061378-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	7a1796249103f4fe986173572bb8a0b9332ecad8e8cf21cff5f11441cf629a44	c79f37a5715c80d7711aabcbca6d4df88f3638b315d7ec0ed9d73e7b47523473	ALTA
379	2026-06-12 16:28:00.632724-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	9f5f2051-1a46-4431-99aa-c3b44ec53811	{"activo": true, "id_rol": 4, "username": "cajero_elalto", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "9f5f2051-1a46-4431-99aa-c3b44ec53811", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": 3, "last_login_at": null, "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal El Alto", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_elalto", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "9f5f2051-1a46-4431-99aa-c3b44ec53811", "updated_at": "2026-06-12T16:28:00.632724-04:00", "id_sucursal": 3, "last_login_at": "2026-06-12T16:28:00.632724-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal El Alto", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	c79f37a5715c80d7711aabcbca6d4df88f3638b315d7ec0ed9d73e7b47523473	3c813911335952c06953776f703d61a9f4a9ad5bc74d6ad2566e77eb863e158f	ALTA
380	2026-06-12 16:28:20.609303-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	9a733efa-12a0-4f43-a560-aebf811dc11a	{"activo": true, "id_rol": 5, "username": "almacen_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "9a733efa-12a0-4f43-a560-aebf811dc11a", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": 1, "last_login_at": null, "bloqueado_hasta": null, "nombre_completo": "Encargado de Almacén Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 5, "username": "almacen_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "9a733efa-12a0-4f43-a560-aebf811dc11a", "updated_at": "2026-06-12T16:28:20.609303-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T16:28:20.609303-04:00", "bloqueado_hasta": null, "nombre_completo": "Encargado de Almacén Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	3c813911335952c06953776f703d61a9f4a9ad5bc74d6ad2566e77eb863e158f	11eb7e275b738c3275aa5aa394eefddf2e05f48b1d53dcb0799302c674e4d34f	ALTA
381	2026-06-12 16:28:47.167669-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	{"activo": true, "id_rol": 6, "username": "ia_bot", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_sucursal": null, "last_login_at": null, "bloqueado_hasta": null, "nombre_completo": "Motor IA de Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 6, "username": "ia_bot", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9", "updated_at": "2026-06-12T16:28:47.167669-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T16:28:47.167669-04:00", "bloqueado_hasta": null, "nombre_completo": "Motor IA de Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	11eb7e275b738c3275aa5aa394eefddf2e05f48b1d53dcb0799302c674e4d34f	e2fbb04e4770f16a6c2920f1f16210949c45fddb904457a2330a23830636578f	ALTA
382	2026-06-12 16:29:37.980496-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T16:27:04.674925-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T16:27:04.674925-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T16:29:37.980496-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T16:29:37.980496-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	e2fbb04e4770f16a6c2920f1f16210949c45fddb904457a2330a23830636578f	21a6de1ebeb4040b52f5a9186f647e60e69d7dbbc125e0eaf9f4571bc5ce40a5	ALTA
383	2026-06-12 16:31:13.34817-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	8bb51c66-7b65-4b6e-8412-e548133f3e4a	{"activo": true, "id_rol": 4, "username": "cajero_sur", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-12T16:27:38.061378-04:00", "id_sucursal": 2, "last_login_at": "2026-06-12T16:27:38.061378-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_sur", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-12T16:31:13.34817-04:00", "id_sucursal": 2, "last_login_at": "2026-06-12T16:31:13.34817-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	21a6de1ebeb4040b52f5a9186f647e60e69d7dbbc125e0eaf9f4571bc5ce40a5	2903c242c999ce146312df94e0ad3b4abe57b6bd4aa1e3cc0c22696d172ebbd0	ALTA
416	2026-06-12 16:48:25.214126-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	84a603df-4f01-4ff8-9d3d-f524bf2cb3b6	\N	{"cantidad": 1.00, "id_venta": "84a603df-4f01-4ff8-9d3d-f524bf2cb3b6", "subtotal": 10.00, "created_at": "2026-06-12T16:48:25.214126-04:00", "id_detalle": 77, "id_producto": 6, "precio_unitario": 10.00}	::1	\N	7bf432899d3dcceb9c4f13ea8304e062a1f47157ef2b90470f4c36f53639fccc	14e70c68f2a53d684f1957fa166663f6b139354adeef7959e17539af9cea5e0b	NORMAL
384	2026-06-12 16:46:36.469308-04	postgres	cajero_sur	CAJERO	2	app	ventas	INSERT	2157eb2c-6d30-4f6d-9214-390eab355514	\N	{"fecha": "2026-06-12T16:46:36.469308-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "2157eb2c-6d30-4f6d-9214-390eab355514", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "created_at": "2026-06-12T16:46:36.469308-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:46:36.469308-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	2903c242c999ce146312df94e0ad3b4abe57b6bd4aa1e3cc0c22696d172ebbd0	b0f49e25044459ea1498178644c7a463bf466f1e945522e9b7664462084f238a	ALTA
385	2026-06-12 16:46:36.469308-04	postgres	cajero_sur	CAJERO	2	app	venta_detalle	INSERT	2157eb2c-6d30-4f6d-9214-390eab355514	\N	{"cantidad": 1.00, "id_venta": "2157eb2c-6d30-4f6d-9214-390eab355514", "subtotal": 6.50, "created_at": "2026-06-12T16:46:36.469308-04:00", "id_detalle": 69, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	b0f49e25044459ea1498178644c7a463bf466f1e945522e9b7664462084f238a	3d94a501feba4ce8aeb79c046555bcc6008f84b72cac46cd39891960f37f2cb0	NORMAL
386	2026-06-12 16:46:36.469308-04	postgres	cajero_sur	CAJERO	2	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 12, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T16:46:36.469308-04:00", "id_producto": 12, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	3d94a501feba4ce8aeb79c046555bcc6008f84b72cac46cd39891960f37f2cb0	b00e868e50ba02efddeba24af9e2e953ad89c5a63500d98848fc813e3293ab3c	ALTA
387	2026-06-12 16:46:36.469308-04	postgres	cajero_sur	CAJERO	2	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T16:46:36.469308-04:00", "cantidad": 1.00, "referencia": "2157eb2c-6d30-4f6d-9214-390eab355514", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 2, "stock_nuevo": 64.00, "id_movimiento": 69, "realizado_por": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "stock_anterior": 65.00}	::1	\N	b00e868e50ba02efddeba24af9e2e953ad89c5a63500d98848fc813e3293ab3c	f2db11741a8324e4e1773208dddbb67a87813212b45cc033042578e1b3e5ac81	ALTA
388	2026-06-12 16:46:36.469308-04	postgres	cajero_sur	CAJERO	2	app	venta_detalle	INSERT	2157eb2c-6d30-4f6d-9214-390eab355514	\N	{"cantidad": 1.00, "id_venta": "2157eb2c-6d30-4f6d-9214-390eab355514", "subtotal": 16.00, "created_at": "2026-06-12T16:46:36.469308-04:00", "id_detalle": 70, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	f2db11741a8324e4e1773208dddbb67a87813212b45cc033042578e1b3e5ac81	ae5b21d4da75422afac385e315e1da9d2103357674a7bdeebde5f8fc3b85d508	NORMAL
389	2026-06-12 16:46:36.469308-04	postgres	cajero_sur	CAJERO	2	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 11, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T16:46:36.469308-04:00", "id_producto": 11, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	ae5b21d4da75422afac385e315e1da9d2103357674a7bdeebde5f8fc3b85d508	813604737c015afd3b6b88c19d30dabf03cea24eda5e3c8ee0ce6852503bdb64	ALTA
390	2026-06-12 16:46:36.469308-04	postgres	cajero_sur	CAJERO	2	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T16:46:36.469308-04:00", "cantidad": 1.00, "referencia": "2157eb2c-6d30-4f6d-9214-390eab355514", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 2, "stock_nuevo": 64.00, "id_movimiento": 70, "realizado_por": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "stock_anterior": 65.00}	::1	\N	813604737c015afd3b6b88c19d30dabf03cea24eda5e3c8ee0ce6852503bdb64	e021b5df03210589ca6bf4057fe5d4912f8893ab46454ce44584d88fbbc8dc2d	ALTA
391	2026-06-12 16:46:36.469308-04	postgres	cajero_sur	CAJERO	2	app	ventas	UPDATE	2157eb2c-6d30-4f6d-9214-390eab355514	{"fecha": "2026-06-12T16:46:36.469308-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "2157eb2c-6d30-4f6d-9214-390eab355514", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "created_at": "2026-06-12T16:46:36.469308-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:46:36.469308-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T16:46:36.469308-04:00", "total": 22.50, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "2157eb2c-6d30-4f6d-9214-390eab355514", "impuesto": 2.93, "subtotal": 22.50, "descuento": 0.00, "id_cajero": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "created_at": "2026-06-12T16:46:36.469308-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:46:36.469308-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	e021b5df03210589ca6bf4057fe5d4912f8893ab46454ce44584d88fbbc8dc2d	03ca96791f9f2d0bde9bbf00eaac86b8c2ffd33485995bc1265fb70fecbf0f78	ALTA
392	2026-06-12 16:47:24.586596-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	552a596d-d877-4513-9ce7-1bf2fd9e3893	\N	{"fecha": "2026-06-12T16:47:24.586596-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 5, "id_venta": "552a596d-d877-4513-9ce7-1bf2fd9e3893", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T16:47:24.586596-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:47:24.586596-04:00", "id_sucursal": 3, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	03ca96791f9f2d0bde9bbf00eaac86b8c2ffd33485995bc1265fb70fecbf0f78	6e6107286befcfd86deefcce9d441302e610eef498706077defd216ebc402594	ALTA
393	2026-06-12 16:47:24.586596-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	552a596d-d877-4513-9ce7-1bf2fd9e3893	\N	{"cantidad": 1.00, "id_venta": "552a596d-d877-4513-9ce7-1bf2fd9e3893", "subtotal": 16.00, "created_at": "2026-06-12T16:47:24.586596-04:00", "id_detalle": 71, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	6e6107286befcfd86deefcce9d441302e610eef498706077defd216ebc402594	8f2823f667c9e5ae8a67dfed78b6101cc9918dac8072ab27b492e9ca3999bc50	NORMAL
394	2026-06-12 16:47:24.586596-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 11, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T16:47:24.586596-04:00", "id_producto": 11, "id_sucursal": 3, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	8f2823f667c9e5ae8a67dfed78b6101cc9918dac8072ab27b492e9ca3999bc50	bade211b8e1026c5b29564fd8ff6cd6fa9a73f7858ff2141de0126c543f7d7ac	ALTA
395	2026-06-12 16:47:24.586596-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T16:47:24.586596-04:00", "cantidad": 1.00, "referencia": "552a596d-d877-4513-9ce7-1bf2fd9e3893", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 3, "stock_nuevo": 69.00, "id_movimiento": 71, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 70.00}	::1	\N	bade211b8e1026c5b29564fd8ff6cd6fa9a73f7858ff2141de0126c543f7d7ac	91ffa5a9a7a70e5c6d1499130c8efdd482c90da0142c3f00f6a12ab37d1b17ca	ALTA
396	2026-06-12 16:47:24.586596-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	552a596d-d877-4513-9ce7-1bf2fd9e3893	\N	{"cantidad": 1.00, "id_venta": "552a596d-d877-4513-9ce7-1bf2fd9e3893", "subtotal": 6.50, "created_at": "2026-06-12T16:47:24.586596-04:00", "id_detalle": 72, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	91ffa5a9a7a70e5c6d1499130c8efdd482c90da0142c3f00f6a12ab37d1b17ca	c4135aa6a4ecfea3c6e39a1b7e10cbd7a5ad1cfaf1de79fdf46e83c3b9fb111e	NORMAL
397	2026-06-12 16:47:24.586596-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 12, "id_sucursal": 3, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T16:47:24.586596-04:00", "id_producto": 12, "id_sucursal": 3, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	c4135aa6a4ecfea3c6e39a1b7e10cbd7a5ad1cfaf1de79fdf46e83c3b9fb111e	d3c90e28918d55e9d152bc855e8744440ae25e621ceeef062a826084917f9a83	ALTA
398	2026-06-12 16:47:24.586596-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T16:47:24.586596-04:00", "cantidad": 1.00, "referencia": "552a596d-d877-4513-9ce7-1bf2fd9e3893", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 3, "stock_nuevo": 69.00, "id_movimiento": 72, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 70.00}	::1	\N	d3c90e28918d55e9d152bc855e8744440ae25e621ceeef062a826084917f9a83	75b51ddf22206f362a997355ba1c2230d9c52306c26e6c145dcf196528769cef	ALTA
399	2026-06-12 16:47:24.586596-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	552a596d-d877-4513-9ce7-1bf2fd9e3893	{"fecha": "2026-06-12T16:47:24.586596-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 5, "id_venta": "552a596d-d877-4513-9ce7-1bf2fd9e3893", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T16:47:24.586596-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:47:24.586596-04:00", "id_sucursal": 3, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T16:47:24.586596-04:00", "total": 22.50, "estado": "COMPLETADA", "id_caja": 5, "id_venta": "552a596d-d877-4513-9ce7-1bf2fd9e3893", "impuesto": 2.93, "subtotal": 22.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T16:47:24.586596-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:47:24.586596-04:00", "id_sucursal": 3, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	75b51ddf22206f362a997355ba1c2230d9c52306c26e6c145dcf196528769cef	67432483af5c01a22e6c222ad846f83a62cafefc08ecc582fee81ab0ac1f26c6	ALTA
400	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	19eb765d-3107-4aa5-a85d-3f9c90b12f20	\N	{"fecha": "2026-06-12T16:47:52.84021-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "19eb765d-3107-4aa5-a85d-3f9c90b12f20", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T16:47:52.84021-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:47:52.84021-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	67432483af5c01a22e6c222ad846f83a62cafefc08ecc582fee81ab0ac1f26c6	33d734217635a1941f7987065bef80e8029090dd76ac9bf9e7818eebc6d9cfc7	ALTA
401	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	19eb765d-3107-4aa5-a85d-3f9c90b12f20	\N	{"cantidad": 1.00, "id_venta": "19eb765d-3107-4aa5-a85d-3f9c90b12f20", "subtotal": 4.00, "created_at": "2026-06-12T16:47:52.84021-04:00", "id_detalle": 73, "id_producto": 13, "precio_unitario": 4.00}	::1	\N	33d734217635a1941f7987065bef80e8029090dd76ac9bf9e7818eebc6d9cfc7	fb49040247edb2cd13f357765f7a41c3ec4643346bc5efac85c51790d3e95596	NORMAL
402	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	13	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 13, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T16:47:52.84021-04:00", "id_producto": 13, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	fb49040247edb2cd13f357765f7a41c3ec4643346bc5efac85c51790d3e95596	40b4dbc6cdcc15bba3964bcf67e1f5be3da89186de8bdf53513613cf32b620eb	ALTA
403	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	13	\N	{"tipo": "VENTA", "fecha": "2026-06-12T16:47:52.84021-04:00", "cantidad": 1.00, "referencia": "19eb765d-3107-4aa5-a85d-3f9c90b12f20", "descripcion": "Salida automática por venta", "id_producto": 13, "id_sucursal": 2, "stock_nuevo": 64.00, "id_movimiento": 73, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 65.00}	::1	\N	40b4dbc6cdcc15bba3964bcf67e1f5be3da89186de8bdf53513613cf32b620eb	f49b1a57dc3f73b559659bb4ed20914f979fb31c0922dafd15466a3fc6e7e694	ALTA
404	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	19eb765d-3107-4aa5-a85d-3f9c90b12f20	\N	{"cantidad": 1.00, "id_venta": "19eb765d-3107-4aa5-a85d-3f9c90b12f20", "subtotal": 18.00, "created_at": "2026-06-12T16:47:52.84021-04:00", "id_detalle": 74, "id_producto": 15, "precio_unitario": 18.00}	::1	\N	f49b1a57dc3f73b559659bb4ed20914f979fb31c0922dafd15466a3fc6e7e694	a6cfd05de326bc843f6a4efc4bdbbdbf7eec7ccabb72a794508883eb41e25ed0	NORMAL
405	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	15	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 15, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-12T16:47:52.84021-04:00", "id_producto": 15, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	a6cfd05de326bc843f6a4efc4bdbbdbf7eec7ccabb72a794508883eb41e25ed0	ac245ba1a28448c621e8b77d5d2ae3b5ba2e79c823c5bebbc3c32a9206d434c7	ALTA
406	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	15	\N	{"tipo": "VENTA", "fecha": "2026-06-12T16:47:52.84021-04:00", "cantidad": 1.00, "referencia": "19eb765d-3107-4aa5-a85d-3f9c90b12f20", "descripcion": "Salida automática por venta", "id_producto": 15, "id_sucursal": 2, "stock_nuevo": 64.00, "id_movimiento": 74, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 65.00}	::1	\N	ac245ba1a28448c621e8b77d5d2ae3b5ba2e79c823c5bebbc3c32a9206d434c7	07024b08deb391cfac9ad8916e8e16fa35971a7e7906720786853d4d44ee8ae1	ALTA
407	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	19eb765d-3107-4aa5-a85d-3f9c90b12f20	\N	{"cantidad": 1.00, "id_venta": "19eb765d-3107-4aa5-a85d-3f9c90b12f20", "subtotal": 20.00, "created_at": "2026-06-12T16:47:52.84021-04:00", "id_detalle": 75, "id_producto": 14, "precio_unitario": 20.00}	::1	\N	07024b08deb391cfac9ad8916e8e16fa35971a7e7906720786853d4d44ee8ae1	2c9b0d59097168eb774e8791663598c384eb273c4edb58790eb4b348761843b6	NORMAL
408	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	14	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 14, "id_sucursal": 2, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-12T16:47:52.84021-04:00", "id_producto": 14, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	2c9b0d59097168eb774e8791663598c384eb273c4edb58790eb4b348761843b6	365e53c38a39bac67bd0f6640891081cabaf791bc6ed91954d5b6de3983f722b	ALTA
409	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	14	\N	{"tipo": "VENTA", "fecha": "2026-06-12T16:47:52.84021-04:00", "cantidad": 1.00, "referencia": "19eb765d-3107-4aa5-a85d-3f9c90b12f20", "descripcion": "Salida automática por venta", "id_producto": 14, "id_sucursal": 2, "stock_nuevo": 64.00, "id_movimiento": 75, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 65.00}	::1	\N	365e53c38a39bac67bd0f6640891081cabaf791bc6ed91954d5b6de3983f722b	1728426bb99b1e69cd67d9e1af2bfab7a9bee6ba9d6020606c1ca70616dd8e35	ALTA
410	2026-06-12 16:47:52.84021-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	19eb765d-3107-4aa5-a85d-3f9c90b12f20	{"fecha": "2026-06-12T16:47:52.84021-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "19eb765d-3107-4aa5-a85d-3f9c90b12f20", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T16:47:52.84021-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:47:52.84021-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T16:47:52.84021-04:00", "total": 42.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "19eb765d-3107-4aa5-a85d-3f9c90b12f20", "impuesto": 5.46, "subtotal": 42.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T16:47:52.84021-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:47:52.84021-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	1728426bb99b1e69cd67d9e1af2bfab7a9bee6ba9d6020606c1ca70616dd8e35	c744258bad95da035b002e87ad410ac5908b2428fde3c60b79d899238c4cf057	ALTA
411	2026-06-12 16:48:03.546385-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T16:29:37.980496-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T16:29:37.980496-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T16:48:03.546385-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T16:48:03.546385-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	c744258bad95da035b002e87ad410ac5908b2428fde3c60b79d899238c4cf057	9fe00e2b86817219f83da93b30f1160e680eabdb78a1883dfc720f2618ddffa6	ALTA
412	2026-06-12 16:48:25.214126-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	84a603df-4f01-4ff8-9d3d-f524bf2cb3b6	\N	{"fecha": "2026-06-12T16:48:25.214126-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "84a603df-4f01-4ff8-9d3d-f524bf2cb3b6", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T16:48:25.214126-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:48:25.214126-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	9fe00e2b86817219f83da93b30f1160e680eabdb78a1883dfc720f2618ddffa6	fd59a3c4ca0eadaef38373f0b83236727aa682c4871e970bbdf08b064c46dafc	ALTA
413	2026-06-12 16:48:25.214126-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	84a603df-4f01-4ff8-9d3d-f524bf2cb3b6	\N	{"cantidad": 1.00, "id_venta": "84a603df-4f01-4ff8-9d3d-f524bf2cb3b6", "subtotal": 16.00, "created_at": "2026-06-12T16:48:25.214126-04:00", "id_detalle": 76, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	fd59a3c4ca0eadaef38373f0b83236727aa682c4871e970bbdf08b064c46dafc	f44871858ddb709976997b7f6ad849861483aa80469a59c26744a5583fd58a37	NORMAL
414	2026-06-12 16:48:25.214126-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T15:10:31.963028-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 71.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T16:48:25.214126-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	f44871858ddb709976997b7f6ad849861483aa80469a59c26744a5583fd58a37	b5f98e2da163ec4e3a9ea883075ebf9f3a4f98427adc43abe2307a05434e93e3	ALTA
415	2026-06-12 16:48:25.214126-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T16:48:25.214126-04:00", "cantidad": 1.00, "referencia": "84a603df-4f01-4ff8-9d3d-f524bf2cb3b6", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 70.00, "id_movimiento": 76, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 71.00}	::1	\N	b5f98e2da163ec4e3a9ea883075ebf9f3a4f98427adc43abe2307a05434e93e3	7bf432899d3dcceb9c4f13ea8304e062a1f47157ef2b90470f4c36f53639fccc	ALTA
417	2026-06-12 16:48:25.214126-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	6	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T15:10:31.963028-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 72.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T16:48:25.214126-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 71.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	14e70c68f2a53d684f1957fa166663f6b139354adeef7959e17539af9cea5e0b	72c5606ed4674c92b3e503b5e1ad92a108591175d1e3a5444eabcdad0ebe48bd	ALTA
418	2026-06-12 16:48:25.214126-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	6	\N	{"tipo": "VENTA", "fecha": "2026-06-12T16:48:25.214126-04:00", "cantidad": 1.00, "referencia": "84a603df-4f01-4ff8-9d3d-f524bf2cb3b6", "descripcion": "Salida automática por venta", "id_producto": 6, "id_sucursal": 1, "stock_nuevo": 71.00, "id_movimiento": 77, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 72.00}	::1	\N	72c5606ed4674c92b3e503b5e1ad92a108591175d1e3a5444eabcdad0ebe48bd	e9d610bb399d930f501054218bd488d3e2a7ae94996db79cec24573f909da161	ALTA
419	2026-06-12 16:48:25.214126-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	84a603df-4f01-4ff8-9d3d-f524bf2cb3b6	{"fecha": "2026-06-12T16:48:25.214126-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "84a603df-4f01-4ff8-9d3d-f524bf2cb3b6", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T16:48:25.214126-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:48:25.214126-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T16:48:25.214126-04:00", "total": 26.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "84a603df-4f01-4ff8-9d3d-f524bf2cb3b6", "impuesto": 3.38, "subtotal": 26.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T16:48:25.214126-04:00", "id_cliente": null, "updated_at": "2026-06-12T16:48:25.214126-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	e9d610bb399d930f501054218bd488d3e2a7ae94996db79cec24573f909da161	3f3280e063ba9eb0dfaba43448eb9008d5a3fce520414919b58a67276f736f42	ALTA
420	2026-06-12 17:11:32.623092-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	feafab27-2208-40af-8bad-8a013c52103a	\N	{"fecha": "2026-06-12T17:11:32.623092-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "feafab27-2208-40af-8bad-8a013c52103a", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T17:11:32.623092-04:00", "id_cliente": null, "updated_at": "2026-06-12T17:11:32.623092-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	3f3280e063ba9eb0dfaba43448eb9008d5a3fce520414919b58a67276f736f42	b526373f9ac335adcaf28c7a61f14556651b87a6047a7265bf30745f632479d4	ALTA
421	2026-06-12 17:11:32.623092-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	feafab27-2208-40af-8bad-8a013c52103a	\N	{"cantidad": 1.00, "id_venta": "feafab27-2208-40af-8bad-8a013c52103a", "subtotal": 6.50, "created_at": "2026-06-12T17:11:32.623092-04:00", "id_detalle": 78, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	b526373f9ac335adcaf28c7a61f14556651b87a6047a7265bf30745f632479d4	bbd750c4d927c855dd9735ec5afb2b3e45392c57a5c7761ef6a98ac2ad929166	NORMAL
422	2026-06-12 17:11:32.623092-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T15:23:01.325518-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T17:11:32.623092-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 63.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	bbd750c4d927c855dd9735ec5afb2b3e45392c57a5c7761ef6a98ac2ad929166	d5b21b6192044e80d0231687f4e910de87fda051ea1f8fa6b5c5646ea073a973	ALTA
423	2026-06-12 17:11:32.623092-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T17:11:32.623092-04:00", "cantidad": 1.00, "referencia": "feafab27-2208-40af-8bad-8a013c52103a", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 63.00, "id_movimiento": 78, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 64.00}	::1	\N	d5b21b6192044e80d0231687f4e910de87fda051ea1f8fa6b5c5646ea073a973	83327739e7e6bfa943182c9c3ace6d48839ba2e8e2bab22a9c6ed3fce27693ca	ALTA
424	2026-06-12 17:11:32.623092-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	feafab27-2208-40af-8bad-8a013c52103a	\N	{"cantidad": 1.00, "id_venta": "feafab27-2208-40af-8bad-8a013c52103a", "subtotal": 5.00, "created_at": "2026-06-12T17:11:32.623092-04:00", "id_detalle": 79, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	83327739e7e6bfa943182c9c3ace6d48839ba2e8e2bab22a9c6ed3fce27693ca	876a7851dbb57fe34fb8baf008be39591d6d44e6944b48a4f2c190be06f2e876	NORMAL
425	2026-06-12 17:11:32.623092-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T15:23:01.325518-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 73.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T17:11:32.623092-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 72.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	876a7851dbb57fe34fb8baf008be39591d6d44e6944b48a4f2c190be06f2e876	ea9c9764dc8f4c0b64846166c3fc37d123233e25e380946082efd3c4ed7f4a69	ALTA
426	2026-06-12 17:11:32.623092-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T17:11:32.623092-04:00", "cantidad": 1.00, "referencia": "feafab27-2208-40af-8bad-8a013c52103a", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 72.00, "id_movimiento": 79, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 73.00}	::1	\N	ea9c9764dc8f4c0b64846166c3fc37d123233e25e380946082efd3c4ed7f4a69	7c090d261bf1538551b0d991ad92949fd3972c98b607e54245715a643952805a	ALTA
437	2026-06-12 18:48:01.549003-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	b1486b17-2d50-4cfe-82be-e3812870c394	\N	{"cantidad": 1.00, "id_venta": "b1486b17-2d50-4cfe-82be-e3812870c394", "subtotal": 16.00, "created_at": "2026-06-12T18:48:01.549003-04:00", "id_detalle": 82, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	0480ff0c19baaddc1cf8dc5e13deb12b6c3a482ba51301162e5ccbc4b1738f6a	b3eb07088ddf055a64e2726a63a38aaf8965ae17ba690e2b8e2323507f0b0d7f	NORMAL
427	2026-06-12 17:11:32.623092-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	feafab27-2208-40af-8bad-8a013c52103a	{"fecha": "2026-06-12T17:11:32.623092-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "feafab27-2208-40af-8bad-8a013c52103a", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T17:11:32.623092-04:00", "id_cliente": null, "updated_at": "2026-06-12T17:11:32.623092-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T17:11:32.623092-04:00", "total": 11.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "feafab27-2208-40af-8bad-8a013c52103a", "impuesto": 1.50, "subtotal": 11.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T17:11:32.623092-04:00", "id_cliente": null, "updated_at": "2026-06-12T17:11:32.623092-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	7c090d261bf1538551b0d991ad92949fd3972c98b607e54245715a643952805a	328da9319a427d23f01a82adadf1e8f0b2154997e4cf07410f399a21bb2ed21a	ALTA
428	2026-06-12 17:12:45.461839-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	6d0099f1-530b-4374-bf0f-126d1028b79c	\N	{"fecha": "2026-06-12T17:12:45.461839-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "6d0099f1-530b-4374-bf0f-126d1028b79c", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T17:12:45.461839-04:00", "id_cliente": null, "updated_at": "2026-06-12T17:12:45.461839-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	328da9319a427d23f01a82adadf1e8f0b2154997e4cf07410f399a21bb2ed21a	90e3e7a448e0eed7ff08a6e4dedcc8770c0ef637281b7551d637d30303a9a67d	ALTA
429	2026-06-12 17:12:45.461839-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	6d0099f1-530b-4374-bf0f-126d1028b79c	\N	{"cantidad": 1.00, "id_venta": "6d0099f1-530b-4374-bf0f-126d1028b79c", "subtotal": 10.00, "created_at": "2026-06-12T17:12:45.461839-04:00", "id_detalle": 80, "id_producto": 6, "precio_unitario": 10.00}	::1	\N	90e3e7a448e0eed7ff08a6e4dedcc8770c0ef637281b7551d637d30303a9a67d	6203d525bfa039c278c0037a2d32dc264aabb6a30d7e03b0f681664522755c53	NORMAL
430	2026-06-12 17:12:45.461839-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	6	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T16:48:25.214126-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 71.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T17:12:45.461839-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	6203d525bfa039c278c0037a2d32dc264aabb6a30d7e03b0f681664522755c53	be71b7751ac291f3e7df326694914afd84eb2af6cf2f32aa5ffa0f1391423d97	ALTA
431	2026-06-12 17:12:45.461839-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	6	\N	{"tipo": "VENTA", "fecha": "2026-06-12T17:12:45.461839-04:00", "cantidad": 1.00, "referencia": "6d0099f1-530b-4374-bf0f-126d1028b79c", "descripcion": "Salida automática por venta", "id_producto": 6, "id_sucursal": 1, "stock_nuevo": 70.00, "id_movimiento": 80, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 71.00}	::1	\N	be71b7751ac291f3e7df326694914afd84eb2af6cf2f32aa5ffa0f1391423d97	6c43b71258873d0d8edfabc2f9b83610b5655caf228db89b13cf3a0fe841d3a0	ALTA
432	2026-06-12 17:12:45.461839-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	6d0099f1-530b-4374-bf0f-126d1028b79c	\N	{"cantidad": 1.00, "id_venta": "6d0099f1-530b-4374-bf0f-126d1028b79c", "subtotal": 16.00, "created_at": "2026-06-12T17:12:45.461839-04:00", "id_detalle": 81, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	6c43b71258873d0d8edfabc2f9b83610b5655caf228db89b13cf3a0fe841d3a0	4cbe918b1ab38d51368ef3d9a4327efa301e8c9aa4be802e61892b0dffb48009	NORMAL
433	2026-06-12 17:12:45.461839-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T16:48:25.214126-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T17:12:45.461839-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	4cbe918b1ab38d51368ef3d9a4327efa301e8c9aa4be802e61892b0dffb48009	54e2ce1906e6e012746ac014e2bd29fb2a6b14ea204f7b98da987805891e271c	ALTA
434	2026-06-12 17:12:45.461839-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T17:12:45.461839-04:00", "cantidad": 1.00, "referencia": "6d0099f1-530b-4374-bf0f-126d1028b79c", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 69.00, "id_movimiento": 81, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 70.00}	::1	\N	54e2ce1906e6e012746ac014e2bd29fb2a6b14ea204f7b98da987805891e271c	7e92c1bf331fbd4b11c248440fbbd33e954bc2d6eba8016c49927958a97dfa72	ALTA
435	2026-06-12 17:12:45.461839-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	6d0099f1-530b-4374-bf0f-126d1028b79c	{"fecha": "2026-06-12T17:12:45.461839-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "6d0099f1-530b-4374-bf0f-126d1028b79c", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T17:12:45.461839-04:00", "id_cliente": null, "updated_at": "2026-06-12T17:12:45.461839-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T17:12:45.461839-04:00", "total": 26.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "6d0099f1-530b-4374-bf0f-126d1028b79c", "impuesto": 3.38, "subtotal": 26.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T17:12:45.461839-04:00", "id_cliente": null, "updated_at": "2026-06-12T17:12:45.461839-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	7e92c1bf331fbd4b11c248440fbbd33e954bc2d6eba8016c49927958a97dfa72	24a4a1a9683a784c083a341ef4c1e2776c9e64c14993a9cc746ab2c9a0436e3f	ALTA
436	2026-06-12 18:48:01.549003-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	b1486b17-2d50-4cfe-82be-e3812870c394	\N	{"fecha": "2026-06-12T18:48:01.549003-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "b1486b17-2d50-4cfe-82be-e3812870c394", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T18:48:01.549003-04:00", "id_cliente": null, "updated_at": "2026-06-12T18:48:01.549003-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	24a4a1a9683a784c083a341ef4c1e2776c9e64c14993a9cc746ab2c9a0436e3f	0480ff0c19baaddc1cf8dc5e13deb12b6c3a482ba51301162e5ccbc4b1738f6a	ALTA
438	2026-06-12 18:48:01.549003-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T17:12:45.461839-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T18:48:01.549003-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 68.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	b3eb07088ddf055a64e2726a63a38aaf8965ae17ba690e2b8e2323507f0b0d7f	a5b59dc018259f5be2e312f42bcf671ccf5ab1d4f5ec1cadd24d5eea44bcbaa3	ALTA
439	2026-06-12 18:48:01.549003-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T18:48:01.549003-04:00", "cantidad": 1.00, "referencia": "b1486b17-2d50-4cfe-82be-e3812870c394", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 68.00, "id_movimiento": 82, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 69.00}	::1	\N	a5b59dc018259f5be2e312f42bcf671ccf5ab1d4f5ec1cadd24d5eea44bcbaa3	afd61ab7a0a2c7f6f99b16a7b8e37577b7ccedcf62f8d63a92bfc6646af68270	ALTA
440	2026-06-12 18:48:01.549003-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	b1486b17-2d50-4cfe-82be-e3812870c394	\N	{"cantidad": 1.00, "id_venta": "b1486b17-2d50-4cfe-82be-e3812870c394", "subtotal": 6.50, "created_at": "2026-06-12T18:48:01.549003-04:00", "id_detalle": 83, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	afd61ab7a0a2c7f6f99b16a7b8e37577b7ccedcf62f8d63a92bfc6646af68270	60febee4e82bcdd545fe283814cb3c800b5bad4ba42bb317dd1802c45503b3a4	NORMAL
441	2026-06-12 18:48:01.549003-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T17:11:32.623092-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 63.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T18:48:01.549003-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 62.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	60febee4e82bcdd545fe283814cb3c800b5bad4ba42bb317dd1802c45503b3a4	62232501ccdabb4be30446cb392524c81c33e98d25eb03de8fbf96a86c8c0679	ALTA
442	2026-06-12 18:48:01.549003-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T18:48:01.549003-04:00", "cantidad": 1.00, "referencia": "b1486b17-2d50-4cfe-82be-e3812870c394", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 62.00, "id_movimiento": 83, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 63.00}	::1	\N	62232501ccdabb4be30446cb392524c81c33e98d25eb03de8fbf96a86c8c0679	0e03a4356cd63b4dee446b0bb65df7ab16f8c0ab67889a8347e87b766f9c4667	ALTA
443	2026-06-12 18:48:01.549003-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	b1486b17-2d50-4cfe-82be-e3812870c394	{"fecha": "2026-06-12T18:48:01.549003-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "b1486b17-2d50-4cfe-82be-e3812870c394", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T18:48:01.549003-04:00", "id_cliente": null, "updated_at": "2026-06-12T18:48:01.549003-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T18:48:01.549003-04:00", "total": 22.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "b1486b17-2d50-4cfe-82be-e3812870c394", "impuesto": 2.93, "subtotal": 22.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T18:48:01.549003-04:00", "id_cliente": null, "updated_at": "2026-06-12T18:48:01.549003-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	0e03a4356cd63b4dee446b0bb65df7ab16f8c0ab67889a8347e87b766f9c4667	f7ff97b902ba87b5c16dc0324a06f2601b98faafd6ab91f4c54d60b942eb95db	ALTA
444	2026-06-12 18:52:52.076786-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	8bb51c66-7b65-4b6e-8412-e548133f3e4a	{"activo": true, "id_rol": 4, "username": "cajero_sur", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-12T16:31:13.34817-04:00", "id_sucursal": 2, "last_login_at": "2026-06-12T16:31:13.34817-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_sur", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-12T18:52:52.076786-04:00", "id_sucursal": 2, "last_login_at": "2026-06-12T18:52:52.076786-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	f7ff97b902ba87b5c16dc0324a06f2601b98faafd6ab91f4c54d60b942eb95db	a79cc4c7b77f2b11c98e6b75e9736ca176240b292131b35d3459b8e082144c05	ALTA
445	2026-06-12 18:53:07.30177-04	postgres	cajero_sur	CAJERO	2	app	ventas	INSERT	8113cbfa-009d-4ff3-88fa-e95f712bedf5	\N	{"fecha": "2026-06-12T18:53:07.30177-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "8113cbfa-009d-4ff3-88fa-e95f712bedf5", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "created_at": "2026-06-12T18:53:07.30177-04:00", "id_cliente": null, "updated_at": "2026-06-12T18:53:07.30177-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	a79cc4c7b77f2b11c98e6b75e9736ca176240b292131b35d3459b8e082144c05	0e6f9aa4606c962c7b581f7296f1db49c6f5e3a1f86a83f57dd677189092ed17	ALTA
446	2026-06-12 18:53:07.30177-04	postgres	cajero_sur	CAJERO	2	app	venta_detalle	INSERT	8113cbfa-009d-4ff3-88fa-e95f712bedf5	\N	{"cantidad": 1.00, "id_venta": "8113cbfa-009d-4ff3-88fa-e95f712bedf5", "subtotal": 6.50, "created_at": "2026-06-12T18:53:07.30177-04:00", "id_detalle": 84, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	0e6f9aa4606c962c7b581f7296f1db49c6f5e3a1f86a83f57dd677189092ed17	f9a3da80f45d34a8833ab919c9e862894d98e86f4d5c4b4e0803aa824802d553	NORMAL
447	2026-06-12 18:53:07.30177-04	postgres	cajero_sur	CAJERO	2	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T16:46:36.469308-04:00", "id_producto": 12, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T18:53:07.30177-04:00", "id_producto": 12, "id_sucursal": 2, "stock_actual": 63.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	f9a3da80f45d34a8833ab919c9e862894d98e86f4d5c4b4e0803aa824802d553	f1177d7c557b392a4876536002083571c64888436fa24ee49759cca522cfa2c2	ALTA
448	2026-06-12 18:53:07.30177-04	postgres	cajero_sur	CAJERO	2	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T18:53:07.30177-04:00", "cantidad": 1.00, "referencia": "8113cbfa-009d-4ff3-88fa-e95f712bedf5", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 2, "stock_nuevo": 63.00, "id_movimiento": 84, "realizado_por": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "stock_anterior": 64.00}	::1	\N	f1177d7c557b392a4876536002083571c64888436fa24ee49759cca522cfa2c2	6765bde40824a4febf20f93b669ce923426ad3a229c608606eb271ce061fb005	ALTA
449	2026-06-12 18:53:07.30177-04	postgres	cajero_sur	CAJERO	2	app	venta_detalle	INSERT	8113cbfa-009d-4ff3-88fa-e95f712bedf5	\N	{"cantidad": 1.00, "id_venta": "8113cbfa-009d-4ff3-88fa-e95f712bedf5", "subtotal": 16.00, "created_at": "2026-06-12T18:53:07.30177-04:00", "id_detalle": 85, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	6765bde40824a4febf20f93b669ce923426ad3a229c608606eb271ce061fb005	5b65089aca148f24c21e267003e154d22cb831af48507e74237d41b878000424	NORMAL
450	2026-06-12 18:53:07.30177-04	postgres	cajero_sur	CAJERO	2	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T16:46:36.469308-04:00", "id_producto": 11, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T18:53:07.30177-04:00", "id_producto": 11, "id_sucursal": 2, "stock_actual": 63.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	5b65089aca148f24c21e267003e154d22cb831af48507e74237d41b878000424	81642da4f2a89766536563de72ed0b9142a3a2c3ce8fddb184b50f815668b327	ALTA
451	2026-06-12 18:53:07.30177-04	postgres	cajero_sur	CAJERO	2	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T18:53:07.30177-04:00", "cantidad": 1.00, "referencia": "8113cbfa-009d-4ff3-88fa-e95f712bedf5", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 2, "stock_nuevo": 63.00, "id_movimiento": 85, "realizado_por": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "stock_anterior": 64.00}	::1	\N	81642da4f2a89766536563de72ed0b9142a3a2c3ce8fddb184b50f815668b327	faf86010cbd1ce0bd443a2033c70d09977d1994e413284726d532a655342d2dd	ALTA
452	2026-06-12 18:53:07.30177-04	postgres	cajero_sur	CAJERO	2	app	ventas	UPDATE	8113cbfa-009d-4ff3-88fa-e95f712bedf5	{"fecha": "2026-06-12T18:53:07.30177-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "8113cbfa-009d-4ff3-88fa-e95f712bedf5", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "created_at": "2026-06-12T18:53:07.30177-04:00", "id_cliente": null, "updated_at": "2026-06-12T18:53:07.30177-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T18:53:07.30177-04:00", "total": 22.50, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "8113cbfa-009d-4ff3-88fa-e95f712bedf5", "impuesto": 2.93, "subtotal": 22.50, "descuento": 0.00, "id_cajero": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "created_at": "2026-06-12T18:53:07.30177-04:00", "id_cliente": null, "updated_at": "2026-06-12T18:53:07.30177-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	faf86010cbd1ce0bd443a2033c70d09977d1994e413284726d532a655342d2dd	45ff5adb5e2549618ce9730809b5d435aee9181712b4579b043ce8175a52c39f	ALTA
453	2026-06-12 19:11:53.715041-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T16:25:15.888115-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T16:25:15.888115-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T19:11:53.715041-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T19:11:53.715041-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	45ff5adb5e2549618ce9730809b5d435aee9181712b4579b043ce8175a52c39f	ad20ab15009437ee782d0cdebcea299f14d60730f40e47e9e025e05d09380f67	ALTA
454	2026-06-12 19:12:42.154824-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T16:48:03.546385-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T16:48:03.546385-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T19:12:42.154824-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T19:12:42.154824-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	ad20ab15009437ee782d0cdebcea299f14d60730f40e47e9e025e05d09380f67	57c87e79028418334bd02182b0bca0c32ee4e25f3577473f6dc17417381e79cd	ALTA
455	2026-06-12 19:14:33.798319-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	a49fdb1b-fbe9-4ee1-ab17-15a337a356b2	\N	{"fecha": "2026-06-12T19:14:33.798319-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a49fdb1b-fbe9-4ee1-ab17-15a337a356b2", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T19:14:33.798319-04:00", "id_cliente": null, "updated_at": "2026-06-12T19:14:33.798319-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	::1	\N	57c87e79028418334bd02182b0bca0c32ee4e25f3577473f6dc17417381e79cd	cf1e2ce5109e11c9a41a87d2db1e1ec2ee069e09750589dcf8bba53f465ba5a8	ALTA
456	2026-06-12 19:14:33.798319-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	a49fdb1b-fbe9-4ee1-ab17-15a337a356b2	\N	{"cantidad": 1.00, "id_venta": "a49fdb1b-fbe9-4ee1-ab17-15a337a356b2", "subtotal": 16.00, "created_at": "2026-06-12T19:14:33.798319-04:00", "id_detalle": 86, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	cf1e2ce5109e11c9a41a87d2db1e1ec2ee069e09750589dcf8bba53f465ba5a8	433afefb9ad9ede8dc26a4b87e9efa1b11dd4568e9ae7accdbc81895e1bf5e77	NORMAL
457	2026-06-12 19:14:33.798319-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T18:48:01.549003-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 68.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T19:14:33.798319-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 67.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	433afefb9ad9ede8dc26a4b87e9efa1b11dd4568e9ae7accdbc81895e1bf5e77	bf4cac37f54f056851d1cfd4c41bdb63c5c68f2c542ec8270bd9e5af73bd71b7	ALTA
458	2026-06-12 19:14:33.798319-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T19:14:33.798319-04:00", "cantidad": 1.00, "referencia": "a49fdb1b-fbe9-4ee1-ab17-15a337a356b2", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 67.00, "id_movimiento": 86, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 68.00}	::1	\N	bf4cac37f54f056851d1cfd4c41bdb63c5c68f2c542ec8270bd9e5af73bd71b7	822fa33e4d41bbb8e9e09764b74275127db1a9cfb98b94c1dac5ad89af06874b	ALTA
459	2026-06-12 19:14:33.798319-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	a49fdb1b-fbe9-4ee1-ab17-15a337a356b2	\N	{"cantidad": 1.00, "id_venta": "a49fdb1b-fbe9-4ee1-ab17-15a337a356b2", "subtotal": 10.00, "created_at": "2026-06-12T19:14:33.798319-04:00", "id_detalle": 87, "id_producto": 6, "precio_unitario": 10.00}	::1	\N	822fa33e4d41bbb8e9e09764b74275127db1a9cfb98b94c1dac5ad89af06874b	238b8582e31c97edfec1d027d45878a8361ff1a044b071588df6e94793eefb99	NORMAL
460	2026-06-12 19:14:33.798319-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	6	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T17:12:45.461839-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T19:14:33.798319-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	238b8582e31c97edfec1d027d45878a8361ff1a044b071588df6e94793eefb99	404949c973f5ac5c4c49f8184a36e435c0aa635042ae284b7ec228799682957c	ALTA
461	2026-06-12 19:14:33.798319-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	6	\N	{"tipo": "VENTA", "fecha": "2026-06-12T19:14:33.798319-04:00", "cantidad": 1.00, "referencia": "a49fdb1b-fbe9-4ee1-ab17-15a337a356b2", "descripcion": "Salida automática por venta", "id_producto": 6, "id_sucursal": 1, "stock_nuevo": 69.00, "id_movimiento": 87, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 70.00}	::1	\N	404949c973f5ac5c4c49f8184a36e435c0aa635042ae284b7ec228799682957c	14b030f3ab491b6c57bf8591160438b68f27c57edb596b3c2352ffa5b500f907	ALTA
462	2026-06-12 19:14:33.798319-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	a49fdb1b-fbe9-4ee1-ab17-15a337a356b2	{"fecha": "2026-06-12T19:14:33.798319-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a49fdb1b-fbe9-4ee1-ab17-15a337a356b2", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T19:14:33.798319-04:00", "id_cliente": null, "updated_at": "2026-06-12T19:14:33.798319-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	{"fecha": "2026-06-12T19:14:33.798319-04:00", "total": 26.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a49fdb1b-fbe9-4ee1-ab17-15a337a356b2", "impuesto": 3.38, "subtotal": 26.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T19:14:33.798319-04:00", "id_cliente": null, "updated_at": "2026-06-12T19:14:33.798319-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	::1	\N	14b030f3ab491b6c57bf8591160438b68f27c57edb596b3c2352ffa5b500f907	85e483154bfa2d1be4705b42c26f50a0e01e35758f5f7fb970b88880e2f5a96f	ALTA
463	2026-06-12 19:57:17.064097-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T19:11:53.715041-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T19:11:53.715041-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T19:57:17.064097-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T19:57:17.064097-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	85e483154bfa2d1be4705b42c26f50a0e01e35758f5f7fb970b88880e2f5a96f	1f2ab75800e3e95410205baa1429252b8453067dbb90f721787f6827c00e9a65	ALTA
464	2026-06-12 20:01:20.523386-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T19:57:17.064097-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T19:57:17.064097-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T20:01:20.523386-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T20:01:20.523386-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	1f2ab75800e3e95410205baa1429252b8453067dbb90f721787f6827c00e9a65	4d0745dadb893b05a004067ed9d1ee0976eb045342092b1a7b2366b91c784b07	ALTA
508	2026-06-12 23:14:38.359105-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	10	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T09:08:01.246131-04:00", "id_producto": 10, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T23:14:38.359105-04:00", "id_producto": 10, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	d0bc217f9615f0a0d2e66b889ac1ef51b64f049361a6c170d5fc21b7f191b881	ef962459faa74af5b216dfc1d1b9358b2dcb5d36abe496e56baeb735ec13e159	ALTA
465	2026-06-12 20:02:08.423585-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	8bb51c66-7b65-4b6e-8412-e548133f3e4a	{"activo": true, "id_rol": 4, "username": "cajero_sur", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-12T18:52:52.076786-04:00", "id_sucursal": 2, "last_login_at": "2026-06-12T18:52:52.076786-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_sur", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-12T20:02:08.423585-04:00", "id_sucursal": 2, "last_login_at": "2026-06-12T20:02:08.423585-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	4d0745dadb893b05a004067ed9d1ee0976eb045342092b1a7b2366b91c784b07	06d32a1d14780f774410ab1a6a350daa01ee857975031d5b33e2d80b5d93bd1a	ALTA
466	2026-06-12 20:02:34.452827-04	postgres	cajero_sur	CAJERO	2	app	ventas	INSERT	d1777694-f063-4de4-ad2d-fa6885ed9afa	\N	{"fecha": "2026-06-12T20:02:34.452827-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "d1777694-f063-4de4-ad2d-fa6885ed9afa", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "created_at": "2026-06-12T20:02:34.452827-04:00", "id_cliente": null, "updated_at": "2026-06-12T20:02:34.452827-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	06d32a1d14780f774410ab1a6a350daa01ee857975031d5b33e2d80b5d93bd1a	ef557b52d368570bce7a3bf967fb6190bc0c9b215c8f75d9a0e72191f642b298	ALTA
467	2026-06-12 20:02:34.452827-04	postgres	cajero_sur	CAJERO	2	app	venta_detalle	INSERT	d1777694-f063-4de4-ad2d-fa6885ed9afa	\N	{"cantidad": 1.00, "id_venta": "d1777694-f063-4de4-ad2d-fa6885ed9afa", "subtotal": 18.00, "created_at": "2026-06-12T20:02:34.452827-04:00", "id_detalle": 88, "id_producto": 15, "precio_unitario": 18.00}	::1	\N	ef557b52d368570bce7a3bf967fb6190bc0c9b215c8f75d9a0e72191f642b298	13aef65b8ba445b434f16ca94a5d050b6316f5672017c664107c77f9de3cf570	NORMAL
468	2026-06-12 20:02:34.452827-04	postgres	cajero_sur	CAJERO	2	app	inventario	UPDATE	15	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-12T16:47:52.84021-04:00", "id_producto": 15, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-12T20:02:34.452827-04:00", "id_producto": 15, "id_sucursal": 2, "stock_actual": 63.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	13aef65b8ba445b434f16ca94a5d050b6316f5672017c664107c77f9de3cf570	b64b6cd6a1c621a9dc5a0698edd7564af883427d791fd107fa9b30931cb7b956	ALTA
469	2026-06-12 20:02:34.452827-04	postgres	cajero_sur	CAJERO	2	app	movimientos_inventario	INSERT	15	\N	{"tipo": "VENTA", "fecha": "2026-06-12T20:02:34.452827-04:00", "cantidad": 1.00, "referencia": "d1777694-f063-4de4-ad2d-fa6885ed9afa", "descripcion": "Salida automática por venta", "id_producto": 15, "id_sucursal": 2, "stock_nuevo": 63.00, "id_movimiento": 88, "realizado_por": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "stock_anterior": 64.00}	::1	\N	b64b6cd6a1c621a9dc5a0698edd7564af883427d791fd107fa9b30931cb7b956	4b647fd6ce31233ee04736779739ea5a19db15d49280e619209cdaf448fd3245	ALTA
470	2026-06-12 20:02:34.452827-04	postgres	cajero_sur	CAJERO	2	app	venta_detalle	INSERT	d1777694-f063-4de4-ad2d-fa6885ed9afa	\N	{"cantidad": 1.00, "id_venta": "d1777694-f063-4de4-ad2d-fa6885ed9afa", "subtotal": 20.00, "created_at": "2026-06-12T20:02:34.452827-04:00", "id_detalle": 89, "id_producto": 14, "precio_unitario": 20.00}	::1	\N	4b647fd6ce31233ee04736779739ea5a19db15d49280e619209cdaf448fd3245	8bf4c154c49f6fc5945c3a4efd78709697d5bb45e5bfca303bfacf023fe7a7c5	NORMAL
471	2026-06-12 20:02:34.452827-04	postgres	cajero_sur	CAJERO	2	app	inventario	UPDATE	14	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-12T16:47:52.84021-04:00", "id_producto": 14, "id_sucursal": 2, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 1", "updated_at": "2026-06-12T20:02:34.452827-04:00", "id_producto": 14, "id_sucursal": 2, "stock_actual": 63.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	8bf4c154c49f6fc5945c3a4efd78709697d5bb45e5bfca303bfacf023fe7a7c5	662073292c12afb151da6ee50571eb7480944bf293d9343d7a519ff749a3ccbf	ALTA
472	2026-06-12 20:02:34.452827-04	postgres	cajero_sur	CAJERO	2	app	movimientos_inventario	INSERT	14	\N	{"tipo": "VENTA", "fecha": "2026-06-12T20:02:34.452827-04:00", "cantidad": 1.00, "referencia": "d1777694-f063-4de4-ad2d-fa6885ed9afa", "descripcion": "Salida automática por venta", "id_producto": 14, "id_sucursal": 2, "stock_nuevo": 63.00, "id_movimiento": 89, "realizado_por": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "stock_anterior": 64.00}	::1	\N	662073292c12afb151da6ee50571eb7480944bf293d9343d7a519ff749a3ccbf	9b3386ec29154c703360e0914a0f808f258d96f3d06cca6441136cc3c0e9c258	ALTA
473	2026-06-12 20:02:34.452827-04	postgres	cajero_sur	CAJERO	2	app	ventas	UPDATE	d1777694-f063-4de4-ad2d-fa6885ed9afa	{"fecha": "2026-06-12T20:02:34.452827-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "d1777694-f063-4de4-ad2d-fa6885ed9afa", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "created_at": "2026-06-12T20:02:34.452827-04:00", "id_cliente": null, "updated_at": "2026-06-12T20:02:34.452827-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T20:02:34.452827-04:00", "total": 38.00, "estado": "COMPLETADA", "id_caja": 3, "id_venta": "d1777694-f063-4de4-ad2d-fa6885ed9afa", "impuesto": 4.94, "subtotal": 38.00, "descuento": 0.00, "id_cajero": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "created_at": "2026-06-12T20:02:34.452827-04:00", "id_cliente": null, "updated_at": "2026-06-12T20:02:34.452827-04:00", "id_sucursal": 2, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	9b3386ec29154c703360e0914a0f808f258d96f3d06cca6441136cc3c0e9c258	37f4ece709d04574efbc03de495c89fa5cea7acc4b607e6b27936bb124c51616	ALTA
509	2026-06-12 23:14:38.359105-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	10	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:14:38.359105-04:00", "cantidad": 1.00, "referencia": "56932c98-e4c8-4aed-98c5-bd583d7a038c", "descripcion": "Salida automática por venta", "id_producto": 10, "id_sucursal": 1, "stock_nuevo": 76.00, "id_movimiento": 96, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 77.00}	::1	\N	ef962459faa74af5b216dfc1d1b9358b2dcb5d36abe496e56baeb735ec13e159	6c51435792d0b7a99ef01c9385d8589e62bb29caf24a6303ccac28e4ac555fdf	ALTA
474	2026-06-12 20:03:19.935207-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T19:12:42.154824-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T19:12:42.154824-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T20:03:19.935207-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T20:03:19.935207-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	37f4ece709d04574efbc03de495c89fa5cea7acc4b607e6b27936bb124c51616	f39857cb5e1bdd835f3c2615b50570b3b24eec86e1e55bf157ccb227f1f6974f	ALTA
475	2026-06-12 20:03:22.616541-04	postgres	cajero_centro	CAJERO	1	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T20:03:19.935207-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T20:03:19.935207-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T20:03:22.616541-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T20:03:22.616541-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	f39857cb5e1bdd835f3c2615b50570b3b24eec86e1e55bf157ccb227f1f6974f	460670983d10d97d84a329be37437c91f78ac2f98914d93548ba96639df2bd2b	ALTA
476	2026-06-12 20:03:51.345475-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	1a0f1b5e-ac77-4887-9c89-7a78fdaca603	\N	{"fecha": "2026-06-12T20:03:51.345475-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "1a0f1b5e-ac77-4887-9c89-7a78fdaca603", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T20:03:51.345475-04:00", "id_cliente": null, "updated_at": "2026-06-12T20:03:51.345475-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	460670983d10d97d84a329be37437c91f78ac2f98914d93548ba96639df2bd2b	c3113ed26789dbbde0f9d6d4a195acff605bb332ac73f7d8f7838a7477b6a859	ALTA
477	2026-06-12 20:03:51.345475-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	1a0f1b5e-ac77-4887-9c89-7a78fdaca603	\N	{"cantidad": 1.00, "id_venta": "1a0f1b5e-ac77-4887-9c89-7a78fdaca603", "subtotal": 16.00, "created_at": "2026-06-12T20:03:51.345475-04:00", "id_detalle": 90, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	c3113ed26789dbbde0f9d6d4a195acff605bb332ac73f7d8f7838a7477b6a859	bdb0d0a7a0e3b8169204d8c76be039cb2cd5e836da5e4a6d3693d8256ab95e71	NORMAL
478	2026-06-12 20:03:51.345475-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T19:14:33.798319-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 67.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T20:03:51.345475-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 66.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	bdb0d0a7a0e3b8169204d8c76be039cb2cd5e836da5e4a6d3693d8256ab95e71	275d332d2d06017dcbcb36222d05e8f55abeb818bfe69d9a800454be2d0d869f	ALTA
479	2026-06-12 20:03:51.345475-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T20:03:51.345475-04:00", "cantidad": 1.00, "referencia": "1a0f1b5e-ac77-4887-9c89-7a78fdaca603", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 66.00, "id_movimiento": 90, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 67.00}	::1	\N	275d332d2d06017dcbcb36222d05e8f55abeb818bfe69d9a800454be2d0d869f	589bf65356e6608c393ab4886dd4e146aa75bcad748dd6dbb13accf831243faf	ALTA
480	2026-06-12 20:03:51.345475-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	1a0f1b5e-ac77-4887-9c89-7a78fdaca603	\N	{"cantidad": 1.00, "id_venta": "1a0f1b5e-ac77-4887-9c89-7a78fdaca603", "subtotal": 6.50, "created_at": "2026-06-12T20:03:51.345475-04:00", "id_detalle": 91, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	589bf65356e6608c393ab4886dd4e146aa75bcad748dd6dbb13accf831243faf	4065da8f78752d3c330fad85a971481acdd01f3bedb9baac56b6a991bb60bee2	NORMAL
481	2026-06-12 20:03:51.345475-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T18:48:01.549003-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 62.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T20:03:51.345475-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 61.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	4065da8f78752d3c330fad85a971481acdd01f3bedb9baac56b6a991bb60bee2	89216bc2c58e0bfb86eec2dc065c043a26af7f207fbbc6210d2393d9f8627ceb	ALTA
482	2026-06-12 20:03:51.345475-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T20:03:51.345475-04:00", "cantidad": 1.00, "referencia": "1a0f1b5e-ac77-4887-9c89-7a78fdaca603", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 61.00, "id_movimiento": 91, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 62.00}	::1	\N	89216bc2c58e0bfb86eec2dc065c043a26af7f207fbbc6210d2393d9f8627ceb	0490597d368a7ddd72e210e85deb747a087663688aa5614ae7347ff2f26b616a	ALTA
510	2026-06-12 23:14:38.359105-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	56932c98-e4c8-4aed-98c5-bd583d7a038c	\N	{"cantidad": 1.00, "id_venta": "56932c98-e4c8-4aed-98c5-bd583d7a038c", "subtotal": 17.50, "created_at": "2026-06-12T23:14:38.359105-04:00", "id_detalle": 97, "id_producto": 16, "precio_unitario": 17.50}	::1	\N	6c51435792d0b7a99ef01c9385d8589e62bb29caf24a6303ccac28e4ac555fdf	b39696428311db1a93f36f56bc5fe48225dfb5ecb3ef30cdc4f3a2f3c793ae81	NORMAL
483	2026-06-12 20:03:51.345475-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	1a0f1b5e-ac77-4887-9c89-7a78fdaca603	{"fecha": "2026-06-12T20:03:51.345475-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "1a0f1b5e-ac77-4887-9c89-7a78fdaca603", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T20:03:51.345475-04:00", "id_cliente": null, "updated_at": "2026-06-12T20:03:51.345475-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T20:03:51.345475-04:00", "total": 22.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "1a0f1b5e-ac77-4887-9c89-7a78fdaca603", "impuesto": 2.93, "subtotal": 22.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T20:03:51.345475-04:00", "id_cliente": null, "updated_at": "2026-06-12T20:03:51.345475-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	0490597d368a7ddd72e210e85deb747a087663688aa5614ae7347ff2f26b616a	eeffb234def74f98d4fc2ce03fdbb75baa85435cdcb0229d332d295d69e939c2	ALTA
484	2026-06-12 21:13:13.212924-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T20:03:22.616541-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T20:03:22.616541-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T21:13:13.212924-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T21:13:13.212924-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	eeffb234def74f98d4fc2ce03fdbb75baa85435cdcb0229d332d295d69e939c2	df0f5c3bce98c0fbac718d24102ca6f46d534609c161712bf3268d1278cea3b4	ALTA
485	2026-06-12 21:17:37.349456-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	1c24c00b-6c64-4706-bfb0-3bfd54671178	\N	{"fecha": "2026-06-12T21:17:37.349456-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "1c24c00b-6c64-4706-bfb0-3bfd54671178", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T21:17:37.349456-04:00", "id_cliente": null, "updated_at": "2026-06-12T21:17:37.349456-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	df0f5c3bce98c0fbac718d24102ca6f46d534609c161712bf3268d1278cea3b4	6c0ca8a4fb8308c65b4c2d54901f8ffba4102b2ab6535d779fdbf361833ad131	ALTA
486	2026-06-12 21:17:37.349456-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	1c24c00b-6c64-4706-bfb0-3bfd54671178	\N	{"cantidad": 2.00, "id_venta": "1c24c00b-6c64-4706-bfb0-3bfd54671178", "subtotal": 17.00, "created_at": "2026-06-12T21:17:37.349456-04:00", "id_detalle": 92, "id_producto": 1, "precio_unitario": 8.50}	::1	\N	6c0ca8a4fb8308c65b4c2d54901f8ffba4102b2ab6535d779fdbf361833ad131	c8a8b80920316f32141084341244e249affe40bfb77d5c7d7fe7f4410edc1ea8	NORMAL
487	2026-06-12 21:17:37.349456-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	1	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-12T00:26:14.147878-04:00", "id_producto": 1, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 2", "updated_at": "2026-06-12T21:17:37.349456-04:00", "id_producto": 1, "id_sucursal": 1, "stock_actual": 75.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	c8a8b80920316f32141084341244e249affe40bfb77d5c7d7fe7f4410edc1ea8	0ade15ef558f70f5cfe300fe5eb4545fb31a7bc3063eee72b3f868b375fb10dc	ALTA
488	2026-06-12 21:17:37.349456-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	1	\N	{"tipo": "VENTA", "fecha": "2026-06-12T21:17:37.349456-04:00", "cantidad": 2.00, "referencia": "1c24c00b-6c64-4706-bfb0-3bfd54671178", "descripcion": "Salida automática por venta", "id_producto": 1, "id_sucursal": 1, "stock_nuevo": 75.00, "id_movimiento": 92, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 77.00}	::1	\N	0ade15ef558f70f5cfe300fe5eb4545fb31a7bc3063eee72b3f868b375fb10dc	73d5b159755cc77c23bc620a036ad2d1edcfa60b45f68c2753c3245bbc76b8bb	ALTA
489	2026-06-12 21:17:37.349456-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	1c24c00b-6c64-4706-bfb0-3bfd54671178	\N	{"cantidad": 1.00, "id_venta": "1c24c00b-6c64-4706-bfb0-3bfd54671178", "subtotal": 7.00, "created_at": "2026-06-12T21:17:37.349456-04:00", "id_detalle": 93, "id_producto": 5, "precio_unitario": 7.00}	::1	\N	73d5b159755cc77c23bc620a036ad2d1edcfa60b45f68c2753c3245bbc76b8bb	0f2aeb90008040788bf4ca532d1dbe94ae99ab65ee79cbe73bd87f29eab42e1b	NORMAL
490	2026-06-12 21:17:37.349456-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	5	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_producto": 5, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T21:17:37.349456-04:00", "id_producto": 5, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	0f2aeb90008040788bf4ca532d1dbe94ae99ab65ee79cbe73bd87f29eab42e1b	be7eb16e5753ca0b72b82626d26ac58faa01a37768d16f211df382f4ef9349cb	ALTA
491	2026-06-12 21:17:37.349456-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	5	\N	{"tipo": "VENTA", "fecha": "2026-06-12T21:17:37.349456-04:00", "cantidad": 1.00, "referencia": "1c24c00b-6c64-4706-bfb0-3bfd54671178", "descripcion": "Salida automática por venta", "id_producto": 5, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 93, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 78.00}	::1	\N	be7eb16e5753ca0b72b82626d26ac58faa01a37768d16f211df382f4ef9349cb	1922f06e9d8b291cab5a3e80834b6664c39a01d3beac2a3fba0a4a1e5a459ef9	ALTA
511	2026-06-12 23:14:38.359105-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	16	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T00:31:02.251429-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 71.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 3", "updated_at": "2026-06-12T23:14:38.359105-04:00", "id_producto": 16, "id_sucursal": 1, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	b39696428311db1a93f36f56bc5fe48225dfb5ecb3ef30cdc4f3a2f3c793ae81	277b40f3ddb9ff75287f552bcd098254f30df5a5de1732d970a0c83b5739cf13	ALTA
492	2026-06-12 21:17:37.349456-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	1c24c00b-6c64-4706-bfb0-3bfd54671178	{"fecha": "2026-06-12T21:17:37.349456-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "1c24c00b-6c64-4706-bfb0-3bfd54671178", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T21:17:37.349456-04:00", "id_cliente": null, "updated_at": "2026-06-12T21:17:37.349456-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T21:17:37.349456-04:00", "total": 24.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "1c24c00b-6c64-4706-bfb0-3bfd54671178", "impuesto": 3.12, "subtotal": 24.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T21:17:37.349456-04:00", "id_cliente": null, "updated_at": "2026-06-12T21:17:37.349456-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	1922f06e9d8b291cab5a3e80834b6664c39a01d3beac2a3fba0a4a1e5a459ef9	2bbef9b01076cf0b1667fd84f88fddaa7610eba4f85a5ceaf73f52cdbd5e1552	ALTA
493	2026-06-12 21:37:17.173862-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T21:13:13.212924-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T21:13:13.212924-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T21:37:17.173862-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T21:37:17.173862-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	2bbef9b01076cf0b1667fd84f88fddaa7610eba4f85a5ceaf73f52cdbd5e1552	ffe4e23aa48aaf682cc1248441f8efcea6384e130d7c66c871e2ffd775e83b76	ALTA
494	2026-06-12 21:38:51.171469-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	dd4828e3-ce9d-47ce-af60-e05b9f9465ed	\N	{"fecha": "2026-06-12T21:38:51.171469-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "dd4828e3-ce9d-47ce-af60-e05b9f9465ed", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T21:38:51.171469-04:00", "id_cliente": null, "updated_at": "2026-06-12T21:38:51.171469-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	ffe4e23aa48aaf682cc1248441f8efcea6384e130d7c66c871e2ffd775e83b76	bcf7b38b0e9aa77010ad2ddf09b65fa69fab40bd9cc3aaca0f6e0d8f974dd06e	ALTA
495	2026-06-12 21:38:51.171469-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	dd4828e3-ce9d-47ce-af60-e05b9f9465ed	\N	{"cantidad": 1.00, "id_venta": "dd4828e3-ce9d-47ce-af60-e05b9f9465ed", "subtotal": 10.00, "created_at": "2026-06-12T21:38:51.171469-04:00", "id_detalle": 94, "id_producto": 6, "precio_unitario": 10.00}	::1	\N	bcf7b38b0e9aa77010ad2ddf09b65fa69fab40bd9cc3aaca0f6e0d8f974dd06e	675e709bfd64df6f34a2e81dbb52ba2e5fc9dc5e3a2de4eda2e0935c1ba4582d	NORMAL
496	2026-06-12 21:38:51.171469-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	6	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T19:14:33.798319-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T21:38:51.171469-04:00", "id_producto": 6, "id_sucursal": 1, "stock_actual": 68.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	675e709bfd64df6f34a2e81dbb52ba2e5fc9dc5e3a2de4eda2e0935c1ba4582d	488dffa81407afac8359ed90661099e420bff2ae202763d518a5217343ba65d1	ALTA
497	2026-06-12 21:38:51.171469-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	6	\N	{"tipo": "VENTA", "fecha": "2026-06-12T21:38:51.171469-04:00", "cantidad": 1.00, "referencia": "dd4828e3-ce9d-47ce-af60-e05b9f9465ed", "descripcion": "Salida automática por venta", "id_producto": 6, "id_sucursal": 1, "stock_nuevo": 68.00, "id_movimiento": 94, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 69.00}	::1	\N	488dffa81407afac8359ed90661099e420bff2ae202763d518a5217343ba65d1	03aa57efa875110d45c9c0130cded08e1a87da6903d60b283456b47b1759b78e	ALTA
498	2026-06-12 21:38:51.171469-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	dd4828e3-ce9d-47ce-af60-e05b9f9465ed	\N	{"cantidad": 1.00, "id_venta": "dd4828e3-ce9d-47ce-af60-e05b9f9465ed", "subtotal": 16.00, "created_at": "2026-06-12T21:38:51.171469-04:00", "id_detalle": 95, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	03aa57efa875110d45c9c0130cded08e1a87da6903d60b283456b47b1759b78e	c3f997f9d7a563f302647f489cf9453ad316ba90124310656dd4cb25e82612fb	NORMAL
499	2026-06-12 21:38:51.171469-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T20:03:51.345475-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 66.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T21:38:51.171469-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	c3f997f9d7a563f302647f489cf9453ad316ba90124310656dd4cb25e82612fb	0142daa9fd18063a197a2eed557de4f95683bf4893d9cadb2b1425e6ea06af1b	ALTA
500	2026-06-12 21:38:51.171469-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T21:38:51.171469-04:00", "cantidad": 1.00, "referencia": "dd4828e3-ce9d-47ce-af60-e05b9f9465ed", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 65.00, "id_movimiento": 95, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 66.00}	::1	\N	0142daa9fd18063a197a2eed557de4f95683bf4893d9cadb2b1425e6ea06af1b	e5ff7e22c7187d516dc494c0cabf13ff00851f2ead587eb109bb18a57a856cb7	ALTA
512	2026-06-12 23:14:38.359105-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	16	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:14:38.359105-04:00", "cantidad": 1.00, "referencia": "56932c98-e4c8-4aed-98c5-bd583d7a038c", "descripcion": "Salida automática por venta", "id_producto": 16, "id_sucursal": 1, "stock_nuevo": 70.00, "id_movimiento": 97, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 71.00}	::1	\N	277b40f3ddb9ff75287f552bcd098254f30df5a5de1732d970a0c83b5739cf13	9418e2ab42273182005dc1bb810e52ccfd07e69622658b524bf2f272a61972f0	ALTA
501	2026-06-12 21:38:51.171469-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	dd4828e3-ce9d-47ce-af60-e05b9f9465ed	{"fecha": "2026-06-12T21:38:51.171469-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "dd4828e3-ce9d-47ce-af60-e05b9f9465ed", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T21:38:51.171469-04:00", "id_cliente": null, "updated_at": "2026-06-12T21:38:51.171469-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T21:38:51.171469-04:00", "total": 26.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "dd4828e3-ce9d-47ce-af60-e05b9f9465ed", "impuesto": 3.38, "subtotal": 26.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-12T21:38:51.171469-04:00", "id_cliente": null, "updated_at": "2026-06-12T21:38:51.171469-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	e5ff7e22c7187d516dc494c0cabf13ff00851f2ead587eb109bb18a57a856cb7	677feba0ab4c6918959024d425f93270064d84f37c20e9f253ccf2093958c611	ALTA
502	2026-06-12 22:32:22.305219-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T20:01:20.523386-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T20:01:20.523386-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T22:32:22.305219-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T22:32:22.305219-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	677feba0ab4c6918959024d425f93270064d84f37c20e9f253ccf2093958c611	a1dccf9bd96ed4a9277fe35244ff2b5861e0fa136dab0e0b94a52258ddf25643	ALTA
503	2026-06-12 22:38:56.912385-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T22:32:22.305219-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T22:32:22.305219-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T22:38:56.912385-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T22:38:56.912385-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	a1dccf9bd96ed4a9277fe35244ff2b5861e0fa136dab0e0b94a52258ddf25643	ef634cdcb6f9c402449a82cca96f658e7e1968e8f9cc40661b318eaa472bafb2	ALTA
504	2026-06-12 22:51:51.293096-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T22:38:56.912385-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T22:38:56.912385-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T22:51:51.293096-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T22:51:51.293096-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	ef634cdcb6f9c402449a82cca96f658e7e1968e8f9cc40661b318eaa472bafb2	37bb074b7b7102ff5f800df61aeda6f26d905edbef1236a143d6086639b621b1	ALTA
505	2026-06-12 23:12:40.676241-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T22:51:51.293096-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T22:51:51.293096-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:12:40.676241-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:12:40.676241-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	37bb074b7b7102ff5f800df61aeda6f26d905edbef1236a143d6086639b621b1	b31fc7fbc1f9a15f2e1e0c88acc8ff7ef3536484343957d0ecddbd6fe79c3d30	ALTA
506	2026-06-12 23:14:38.359105-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	56932c98-e4c8-4aed-98c5-bd583d7a038c	\N	{"fecha": "2026-06-12T23:14:38.359105-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "56932c98-e4c8-4aed-98c5-bd583d7a038c", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:14:38.359105-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:14:38.359105-04:00", "id_sucursal": 1, "metodo_pago": "QR", "observacion": null}	::1	\N	b31fc7fbc1f9a15f2e1e0c88acc8ff7ef3536484343957d0ecddbd6fe79c3d30	3833c2260e772902fe7e51343c78f1d18f8f30ea41b27b7e904795332e257f97	ALTA
507	2026-06-12 23:14:38.359105-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	56932c98-e4c8-4aed-98c5-bd583d7a038c	\N	{"cantidad": 1.00, "id_venta": "56932c98-e4c8-4aed-98c5-bd583d7a038c", "subtotal": 8.00, "created_at": "2026-06-12T23:14:38.359105-04:00", "id_detalle": 96, "id_producto": 10, "precio_unitario": 8.00}	::1	\N	3833c2260e772902fe7e51343c78f1d18f8f30ea41b27b7e904795332e257f97	d0bc217f9615f0a0d2e66b889ac1ef51b64f049361a6c170d5fc21b7f191b881	NORMAL
513	2026-06-12 23:14:38.359105-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	56932c98-e4c8-4aed-98c5-bd583d7a038c	{"fecha": "2026-06-12T23:14:38.359105-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "56932c98-e4c8-4aed-98c5-bd583d7a038c", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:14:38.359105-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:14:38.359105-04:00", "id_sucursal": 1, "metodo_pago": "QR", "observacion": null}	{"fecha": "2026-06-12T23:14:38.359105-04:00", "total": 25.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "56932c98-e4c8-4aed-98c5-bd583d7a038c", "impuesto": 3.32, "subtotal": 25.50, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:14:38.359105-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:14:38.359105-04:00", "id_sucursal": 1, "metodo_pago": "QR", "observacion": null}	::1	\N	9418e2ab42273182005dc1bb810e52ccfd07e69622658b524bf2f272a61972f0	13e23b18dc0290bea2f294bb7cdecc7224cfc9f1d9938d0fd9735a1f547b6020	ALTA
514	2026-06-12 23:16:02.155609-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:12:40.676241-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:12:40.676241-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:16:02.155609-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:16:02.155609-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	13e23b18dc0290bea2f294bb7cdecc7224cfc9f1d9938d0fd9735a1f547b6020	60e5271a8a691b43cfa8ddf13e81ca7e75bae04a084e4a0b47a1f24f0c002598	ALTA
515	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	d49d8c29-7795-41d3-98a4-45241f33fb8a	\N	{"fecha": "2026-06-12T23:17:45.042809-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:17:45.042809-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	60e5271a8a691b43cfa8ddf13e81ca7e75bae04a084e4a0b47a1f24f0c002598	78009abdeea5331765f693dcb427c544a6d345d1025bfd082321f05da04e6015	ALTA
516	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	d49d8c29-7795-41d3-98a4-45241f33fb8a	\N	{"cantidad": 1.00, "id_venta": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "subtotal": 16.00, "created_at": "2026-06-12T23:17:45.042809-04:00", "id_detalle": 98, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	78009abdeea5331765f693dcb427c544a6d345d1025bfd082321f05da04e6015	9cff84a0659eeaa78e41e0505f4302472ffc422919ebbe73db503db7af59ef22	NORMAL
517	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T21:38:51.171469-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 65.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	9cff84a0659eeaa78e41e0505f4302472ffc422919ebbe73db503db7af59ef22	db471a2cd5d23727461964cbb134d55dbf7e47bbd5372a330d1c7068e3361aa2	ALTA
518	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:17:45.042809-04:00", "cantidad": 1.00, "referencia": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 64.00, "id_movimiento": 98, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 65.00}	::1	\N	db471a2cd5d23727461964cbb134d55dbf7e47bbd5372a330d1c7068e3361aa2	587b7628f9cded9546f0a62e071bb2b621742070f19e5e8fffea7104ea84a55c	ALTA
519	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	d49d8c29-7795-41d3-98a4-45241f33fb8a	\N	{"cantidad": 1.00, "id_venta": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "subtotal": 6.50, "created_at": "2026-06-12T23:17:45.042809-04:00", "id_detalle": 99, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	587b7628f9cded9546f0a62e071bb2b621742070f19e5e8fffea7104ea84a55c	c91923bbaaf5cef1f7c3b626d750b84b2c2226947fdb876b120558c89c15c851	NORMAL
520	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T20:03:51.345475-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 61.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 60.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	c91923bbaaf5cef1f7c3b626d750b84b2c2226947fdb876b120558c89c15c851	1b92f91ec1ff9e09d0283b82d0eb63c5bdad7a5ae4e5b69d71b7237a24a8e9e3	ALTA
521	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:17:45.042809-04:00", "cantidad": 1.00, "referencia": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 60.00, "id_movimiento": 99, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 61.00}	::1	\N	1b92f91ec1ff9e09d0283b82d0eb63c5bdad7a5ae4e5b69d71b7237a24a8e9e3	fc4ef7415732b2664da9956252958af573ff5a97b7078dc36739a755321eb622	ALTA
522	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	d49d8c29-7795-41d3-98a4-45241f33fb8a	\N	{"cantidad": 2.00, "id_venta": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "subtotal": 10.00, "created_at": "2026-06-12T23:17:45.042809-04:00", "id_detalle": 100, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	fc4ef7415732b2664da9956252958af573ff5a97b7078dc36739a755321eb622	e26362b8bfc82f3aa66036e9389280fc489ba20497091130d7c1a4ab751f2883	NORMAL
523	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T17:11:32.623092-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 72.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e26362b8bfc82f3aa66036e9389280fc489ba20497091130d7c1a4ab751f2883	97f82bca7ae11eacaf86d66f9ffc28b4ab5da8765115f1e4a53984d586791674	ALTA
524	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:17:45.042809-04:00", "cantidad": 2.00, "referencia": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 70.00, "id_movimiento": 100, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 72.00}	::1	\N	97f82bca7ae11eacaf86d66f9ffc28b4ab5da8765115f1e4a53984d586791674	47968d1afb2eec8fc5b2a0fdad6ad10c33643e481f0a8fcac9cbfb7cd3e17c77	ALTA
525	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	d49d8c29-7795-41d3-98a4-45241f33fb8a	\N	{"cantidad": 1.00, "id_venta": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "subtotal": 0.70, "created_at": "2026-06-12T23:17:45.042809-04:00", "id_detalle": 101, "id_producto": 18, "precio_unitario": 0.70}	::1	\N	47968d1afb2eec8fc5b2a0fdad6ad10c33643e481f0a8fcac9cbfb7cd3e17c77	56a8ab8426ef75ee2a462d5e1520091516ffb1911c7e7a34d79e96ed49a5986d	NORMAL
526	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	18	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T00:26:06.580766-04:00", "id_producto": 18, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_producto": 18, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	56a8ab8426ef75ee2a462d5e1520091516ffb1911c7e7a34d79e96ed49a5986d	e6c9b1a772ef96f41fc2503903ac16320c70d38502ff4d4fa7667e2aeeca008c	ALTA
527	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	18	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:17:45.042809-04:00", "cantidad": 1.00, "referencia": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "descripcion": "Salida automática por venta", "id_producto": 18, "id_sucursal": 1, "stock_nuevo": 78.00, "id_movimiento": 101, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 79.00}	::1	\N	e6c9b1a772ef96f41fc2503903ac16320c70d38502ff4d4fa7667e2aeeca008c	476ffa92f7705711209166c6d779c81ee2b83c0a941d1d6407092148c3e23e27	ALTA
528	2026-06-12 23:17:45.042809-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	d49d8c29-7795-41d3-98a4-45241f33fb8a	{"fecha": "2026-06-12T23:17:45.042809-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:17:45.042809-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T23:17:45.042809-04:00", "total": 33.20, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "d49d8c29-7795-41d3-98a4-45241f33fb8a", "impuesto": 4.32, "subtotal": 33.20, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:17:45.042809-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	476ffa92f7705711209166c6d779c81ee2b83c0a941d1d6407092148c3e23e27	6e1818fea69e820f4c0f46ca298408fc64a2647a94212529ce2295813cc3c5e1	ALTA
529	2026-06-12 23:22:15.81431-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:16:02.155609-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:16:02.155609-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:22:15.81431-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:22:15.81431-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	6e1818fea69e820f4c0f46ca298408fc64a2647a94212529ce2295813cc3c5e1	58fcba447c5095cfc464ccd79f1928f30d9ff1f1c46b6007141fd76e2909337e	ALTA
530	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	d3d6f4e6-1902-44c3-b708-835e8a702b51	\N	{"fecha": "2026-06-12T23:23:14.248966-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 2, "id_venta": "d3d6f4e6-1902-44c3-b708-835e8a702b51", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:23:14.248966-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:23:14.248966-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	58fcba447c5095cfc464ccd79f1928f30d9ff1f1c46b6007141fd76e2909337e	6f31dc0a98c7efa925d042af8a246b3d54c99971a127dcbfecb43d0d011b4a4a	ALTA
531	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	d3d6f4e6-1902-44c3-b708-835e8a702b51	\N	{"cantidad": 1.00, "id_venta": "d3d6f4e6-1902-44c3-b708-835e8a702b51", "subtotal": 6.50, "created_at": "2026-06-12T23:23:14.248966-04:00", "id_detalle": 102, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	6f31dc0a98c7efa925d042af8a246b3d54c99971a127dcbfecb43d0d011b4a4a	68a288824379961cb15fd01f4a865493648631bf6309792bc6493333d24b3900	NORMAL
532	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 60.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T23:23:14.248966-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 59.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	68a288824379961cb15fd01f4a865493648631bf6309792bc6493333d24b3900	07d79ec031c179eb32d214c597d3224fc868838d76fb974243ea8f38634a911f	ALTA
533	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:23:14.248966-04:00", "cantidad": 1.00, "referencia": "d3d6f4e6-1902-44c3-b708-835e8a702b51", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 59.00, "id_movimiento": 102, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 60.00}	::1	\N	07d79ec031c179eb32d214c597d3224fc868838d76fb974243ea8f38634a911f	2f4abfb6379562f0ee0c7eaf607933c7b5414d5acc3cf4796718c5f7b1e1c0cd	ALTA
534	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	d3d6f4e6-1902-44c3-b708-835e8a702b51	\N	{"cantidad": 1.00, "id_venta": "d3d6f4e6-1902-44c3-b708-835e8a702b51", "subtotal": 0.70, "created_at": "2026-06-12T23:23:14.248966-04:00", "id_detalle": 103, "id_producto": 18, "precio_unitario": 0.70}	::1	\N	2f4abfb6379562f0ee0c7eaf607933c7b5414d5acc3cf4796718c5f7b1e1c0cd	6d8d68df2662a0278c943167bbd3adf4f43ef073784018cc9b7a14bbc1a62bcd	NORMAL
535	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	18	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_producto": 18, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T23:23:14.248966-04:00", "id_producto": 18, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	6d8d68df2662a0278c943167bbd3adf4f43ef073784018cc9b7a14bbc1a62bcd	a933f167a32e28561dd734d4ce8dcff051be8fbc36eac0f25d9d547efd4159bb	ALTA
536	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	18	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:23:14.248966-04:00", "cantidad": 1.00, "referencia": "d3d6f4e6-1902-44c3-b708-835e8a702b51", "descripcion": "Salida automática por venta", "id_producto": 18, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 103, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 78.00}	::1	\N	a933f167a32e28561dd734d4ce8dcff051be8fbc36eac0f25d9d547efd4159bb	7174970fd5d373f0becad89c32e7724053e27a79215a103e74361019b1b531d4	ALTA
537	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	d3d6f4e6-1902-44c3-b708-835e8a702b51	\N	{"cantidad": 1.00, "id_venta": "d3d6f4e6-1902-44c3-b708-835e8a702b51", "subtotal": 5.00, "created_at": "2026-06-12T23:23:14.248966-04:00", "id_detalle": 104, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	7174970fd5d373f0becad89c32e7724053e27a79215a103e74361019b1b531d4	e554cfaab76a903666765bb35adf114aee8b6e0ad26332303822297ec1d3985f	NORMAL
538	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 70.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T23:23:14.248966-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	e554cfaab76a903666765bb35adf114aee8b6e0ad26332303822297ec1d3985f	621a0a1462c569af2e1c4b11dcc29dfba67a49a5141200f70b0d95083697fd9e	ALTA
539	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:23:14.248966-04:00", "cantidad": 1.00, "referencia": "d3d6f4e6-1902-44c3-b708-835e8a702b51", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 69.00, "id_movimiento": 104, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 70.00}	::1	\N	621a0a1462c569af2e1c4b11dcc29dfba67a49a5141200f70b0d95083697fd9e	52e6973a3efc107cd63a61291d60eb0bb8e630bfeebd5dbbb9f5a1be76490ad2	ALTA
540	2026-06-12 23:23:14.248966-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	d3d6f4e6-1902-44c3-b708-835e8a702b51	{"fecha": "2026-06-12T23:23:14.248966-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 2, "id_venta": "d3d6f4e6-1902-44c3-b708-835e8a702b51", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:23:14.248966-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:23:14.248966-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-12T23:23:14.248966-04:00", "total": 12.20, "estado": "COMPLETADA", "id_caja": 2, "id_venta": "d3d6f4e6-1902-44c3-b708-835e8a702b51", "impuesto": 1.59, "subtotal": 12.20, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:23:14.248966-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:23:14.248966-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	52e6973a3efc107cd63a61291d60eb0bb8e630bfeebd5dbbb9f5a1be76490ad2	8abbc925a9e71ec7aa3afa98d91ed4333d3bfcb738e72dfd2fc1b53679831b03	ALTA
541	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	ventas	INSERT	800651ca-35da-47ca-8c3a-9440a5d16d86	\N	{"fecha": "2026-06-12T23:24:22.002705-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "800651ca-35da-47ca-8c3a-9440a5d16d86", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:24:22.002705-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:24:22.002705-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	::1	\N	8abbc925a9e71ec7aa3afa98d91ed4333d3bfcb738e72dfd2fc1b53679831b03	1d0c94581ff3296f299dc91d135711b7b3835f70c2d9e388ce04d83114e29af0	ALTA
542	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	800651ca-35da-47ca-8c3a-9440a5d16d86	\N	{"cantidad": 1.00, "id_venta": "800651ca-35da-47ca-8c3a-9440a5d16d86", "subtotal": 30.00, "created_at": "2026-06-12T23:24:22.002705-04:00", "id_detalle": 105, "id_producto": 20, "precio_unitario": 30.00}	::1	\N	1d0c94581ff3296f299dc91d135711b7b3835f70c2d9e388ce04d83114e29af0	6ec23560874bd71679da94d310954f811d94f6c331fbc96d3903f8cdf80140bb	NORMAL
543	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	20	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 20, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 7", "updated_at": "2026-06-12T23:24:22.002705-04:00", "id_producto": 20, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	6ec23560874bd71679da94d310954f811d94f6c331fbc96d3903f8cdf80140bb	601c6ad4a83e761bc549df4f1c772afd5481662e333635170c92289ce44313dc	ALTA
544	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	20	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:24:22.002705-04:00", "cantidad": 1.00, "referencia": "800651ca-35da-47ca-8c3a-9440a5d16d86", "descripcion": "Salida automática por venta", "id_producto": 20, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 105, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	601c6ad4a83e761bc549df4f1c772afd5481662e333635170c92289ce44313dc	f81c77735510754bf4a227bd9e011c17b828e70c9d6d2583425963fe07921944	ALTA
545	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	800651ca-35da-47ca-8c3a-9440a5d16d86	\N	{"cantidad": 1.00, "id_venta": "800651ca-35da-47ca-8c3a-9440a5d16d86", "subtotal": 4.80, "created_at": "2026-06-12T23:24:22.002705-04:00", "id_detalle": 106, "id_producto": 3, "precio_unitario": 4.80}	::1	\N	f81c77735510754bf4a227bd9e011c17b828e70c9d6d2583425963fe07921944	eab2cfdd59a2af5db703cb31052e53fb885f1c17e29ac7160024b8b42ddd21ae	NORMAL
546	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	3	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-11T11:51:06.85233-04:00", "id_producto": 3, "id_sucursal": 1, "stock_actual": 80.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T23:24:22.002705-04:00", "id_producto": 3, "id_sucursal": 1, "stock_actual": 79.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	eab2cfdd59a2af5db703cb31052e53fb885f1c17e29ac7160024b8b42ddd21ae	0947c5045117df549f676baf4f544d1e0ba36647441b6725c4deeb56c3f30d39	ALTA
547	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	3	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:24:22.002705-04:00", "cantidad": 1.00, "referencia": "800651ca-35da-47ca-8c3a-9440a5d16d86", "descripcion": "Salida automática por venta", "id_producto": 3, "id_sucursal": 1, "stock_nuevo": 79.00, "id_movimiento": 106, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 80.00}	::1	\N	0947c5045117df549f676baf4f544d1e0ba36647441b6725c4deeb56c3f30d39	0a24ea0374b125268f23eb3c8b3f8d70e5731bda6146fb79d9eba5286e78220a	ALTA
548	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	venta_detalle	INSERT	800651ca-35da-47ca-8c3a-9440a5d16d86	\N	{"cantidad": 1.00, "id_venta": "800651ca-35da-47ca-8c3a-9440a5d16d86", "subtotal": 18.00, "created_at": "2026-06-12T23:24:22.002705-04:00", "id_detalle": 107, "id_producto": 17, "precio_unitario": 18.00}	::1	\N	0a24ea0374b125268f23eb3c8b3f8d70e5731bda6146fb79d9eba5286e78220a	887248bd5ecd70f158abd219a46f2f2b9e531244afef97cac93a512bb433ff76	NORMAL
549	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	inventario	UPDATE	17	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T00:30:31.148449-04:00", "id_producto": 17, "id_sucursal": 1, "stock_actual": 78.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 4", "updated_at": "2026-06-12T23:24:22.002705-04:00", "id_producto": 17, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	887248bd5ecd70f158abd219a46f2f2b9e531244afef97cac93a512bb433ff76	a73f55cc90910de98b71912d7fdefb0f45bcd73b8c151f736b1127ff6481875d	ALTA
550	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	movimientos_inventario	INSERT	17	\N	{"tipo": "VENTA", "fecha": "2026-06-12T23:24:22.002705-04:00", "cantidad": 1.00, "referencia": "800651ca-35da-47ca-8c3a-9440a5d16d86", "descripcion": "Salida automática por venta", "id_producto": 17, "id_sucursal": 1, "stock_nuevo": 77.00, "id_movimiento": 107, "realizado_por": "d59131e8-889f-4620-a173-69299bf7ce0e", "stock_anterior": 78.00}	::1	\N	a73f55cc90910de98b71912d7fdefb0f45bcd73b8c151f736b1127ff6481875d	7c2f5c7e37106c2b290364aa4c5aba763f50b366dc1e6c4a3fbf5cb0dfe6fbe7	ALTA
551	2026-06-12 23:24:22.002705-04	postgres	admin	ADMIN	\N	app	ventas	UPDATE	800651ca-35da-47ca-8c3a-9440a5d16d86	{"fecha": "2026-06-12T23:24:22.002705-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "800651ca-35da-47ca-8c3a-9440a5d16d86", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:24:22.002705-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:24:22.002705-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	{"fecha": "2026-06-12T23:24:22.002705-04:00", "total": 52.80, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "800651ca-35da-47ca-8c3a-9440a5d16d86", "impuesto": 6.86, "subtotal": 52.80, "descuento": 0.00, "id_cajero": "d59131e8-889f-4620-a173-69299bf7ce0e", "created_at": "2026-06-12T23:24:22.002705-04:00", "id_cliente": null, "updated_at": "2026-06-12T23:24:22.002705-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	::1	\N	7c2f5c7e37106c2b290364aa4c5aba763f50b366dc1e6c4a3fbf5cb0dfe6fbe7	d0f65e5d4657a19f0598341686212f8253550f0ed46709ec666b6c3165e2f2d2	ALTA
552	2026-06-12 23:26:34.079059-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	{"activo": true, "id_rol": 6, "username": "ia_bot", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9", "updated_at": "2026-06-12T16:28:47.167669-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T16:28:47.167669-04:00", "bloqueado_hasta": null, "nombre_completo": "Motor IA de Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 6, "username": "ia_bot", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9", "updated_at": "2026-06-12T23:26:34.079059-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:26:34.079059-04:00", "bloqueado_hasta": null, "nombre_completo": "Motor IA de Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	d0f65e5d4657a19f0598341686212f8253550f0ed46709ec666b6c3165e2f2d2	a779b3050874ab1c258fe098580a87be8d28e64d10344e0a91bc0c48190bc2dc	ALTA
575	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	\N	{"cantidad": 1.00, "id_venta": "5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe", "subtotal": 5.00, "created_at": "2026-06-13T15:52:56.530564-04:00", "id_detalle": 110, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	09a6470ad21ede89ff454b60941d25482685c070e77c42b727b799fb55ad2cb3	b79050e898de4f4b49de7222467472acdb52345f9bb9db487d6320f917d3deed	NORMAL
605	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	759f4f61-080d-443b-aa82-995590bfc1d9	\N	{"cantidad": 1.00, "id_venta": "759f4f61-080d-443b-aa82-995590bfc1d9", "subtotal": 6.50, "created_at": "2026-06-13T16:07:58.268597-04:00", "id_detalle": 117, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	5867b47cb56574707a05eab623dadf122afb40b5500989a3c9660ebf035cb1a6	71f4d9226e253ad58ea8ba1d6a5b5bbf70014820fa519c503a4da3c4f313853c	NORMAL
553	2026-06-12 23:27:00.883263-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:22:15.81431-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:22:15.81431-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:27:00.883263-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:27:00.883263-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	a779b3050874ab1c258fe098580a87be8d28e64d10344e0a91bc0c48190bc2dc	f2173f3a0c977602ab94649a3b88684f2a750f76a4be386b969da2abd2be970c	ALTA
554	2026-06-12 23:42:06.268587-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:27:00.883263-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:27:00.883263-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:42:06.268587-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:42:06.268587-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	f2173f3a0c977602ab94649a3b88684f2a750f76a4be386b969da2abd2be970c	38527693115f9c88eab6bbcef224b8e6fb0d404ea302977fdbad76136adb96b8	ALTA
555	2026-06-12 23:50:45.911685-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:42:06.268587-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:42:06.268587-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:50:45.911685-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:50:45.911685-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	38527693115f9c88eab6bbcef224b8e6fb0d404ea302977fdbad76136adb96b8	0d304dc8be4e341ba9d4fa4471901ac2719749b83fca589e5f0902fe1ce2e533	ALTA
556	2026-06-12 23:58:22.261605-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:50:45.911685-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:50:45.911685-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:58:22.261605-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:58:22.261605-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	0d304dc8be4e341ba9d4fa4471901ac2719749b83fca589e5f0902fe1ce2e533	993af8a1b23a5884f6d6b8a3a23cc21e38bb94b2c7f8f33f0c63cacc6b179623	ALTA
557	2026-06-13 09:28:31.067738-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-12T23:58:22.261605-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:58:22.261605-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T09:28:31.067738-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T09:28:31.067738-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	993af8a1b23a5884f6d6b8a3a23cc21e38bb94b2c7f8f33f0c63cacc6b179623	414513431b76e4de25526e29adbe82f88b21ddeec93c7a9a65804f2eb06e6cee	ALTA
558	2026-06-13 09:44:17.895709-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T09:28:31.067738-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T09:28:31.067738-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T09:44:17.895709-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T09:44:17.895709-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	414513431b76e4de25526e29adbe82f88b21ddeec93c7a9a65804f2eb06e6cee	b9d5784abe221a8519a68d1b0c15998fe1f856466a595a6c7eec986d762c8f47	ALTA
559	2026-06-13 10:10:06.03852-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T09:44:17.895709-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T09:44:17.895709-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T10:10:06.03852-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T10:10:06.03852-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	b9d5784abe221a8519a68d1b0c15998fe1f856466a595a6c7eec986d762c8f47	5c45812853883b076b41ec18afd9b32906bfc297e9062dea2bc660ca6bc0ad58	ALTA
560	2026-06-13 11:54:59.77671-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T10:10:06.03852-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T10:10:06.03852-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T11:54:59.77671-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T11:54:59.77671-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	5c45812853883b076b41ec18afd9b32906bfc297e9062dea2bc660ca6bc0ad58	160db889a7500360939aad0be1cd1412ff1a90dfd27419a30f75955227ccdc21	ALTA
561	2026-06-13 11:55:07.964894-04	postgres	admin	ADMIN	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-12T21:37:17.173862-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T21:37:17.173862-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T11:55:07.964894-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T11:55:07.964894-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	160db889a7500360939aad0be1cd1412ff1a90dfd27419a30f75955227ccdc21	caf7f6474dc28117ab8ded43516927e123c673f588d2f51bc97c20a12dfa5c3d	ALTA
562	2026-06-13 14:50:46.418334-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T11:54:59.77671-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T11:54:59.77671-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T14:50:46.418334-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T14:50:46.418334-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	caf7f6474dc28117ab8ded43516927e123c673f588d2f51bc97c20a12dfa5c3d	d8669d494c1359f518f82c07b5819b46f0f389f02bf0607503ab2bae0f65fe0e	ALTA
563	2026-06-13 15:02:44.95931-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T14:50:46.418334-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T14:50:46.418334-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T15:02:44.95931-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T15:02:44.95931-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	d8669d494c1359f518f82c07b5819b46f0f389f02bf0607503ab2bae0f65fe0e	5b36979f60f40ff5531aae2994e5dc8d0e3b1c0912dd7d92fbfc3665f296b8df	ALTA
564	2026-06-13 15:03:27.018944-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T11:55:07.964894-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T11:55:07.964894-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T15:03:27.018944-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T15:03:27.018944-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	5b36979f60f40ff5531aae2994e5dc8d0e3b1c0912dd7d92fbfc3665f296b8df	7897471cf90b22140a1be0582880bf3a9f1f9ce1d23482cd53c3a3e2b7065595	ALTA
565	2026-06-13 15:51:36.028166-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T15:03:27.018944-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T15:03:27.018944-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T15:51:36.028166-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T15:51:36.028166-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	7897471cf90b22140a1be0582880bf3a9f1f9ce1d23482cd53c3a3e2b7065595	d104acf8decdb62fc537d7a94c9c9d6066197b6adfb757c19898c9aed5355ad1	ALTA
566	2026-06-13 15:52:26.770863-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	52ba9653-6aa9-463c-aac0-a43dc059cb66	\N	{"fecha": "2026-06-13T15:52:26.770863-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "52ba9653-6aa9-463c-aac0-a43dc059cb66", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T15:52:26.770863-04:00", "id_cliente": null, "updated_at": "2026-06-13T15:52:26.770863-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	d104acf8decdb62fc537d7a94c9c9d6066197b6adfb757c19898c9aed5355ad1	cbcdfd9460525a8050386b58b1fad58bc18ab71290d5dc60358fc5999520d9fb	ALTA
567	2026-06-13 15:52:26.770863-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	52ba9653-6aa9-463c-aac0-a43dc059cb66	\N	{"cantidad": 1.00, "id_venta": "52ba9653-6aa9-463c-aac0-a43dc059cb66", "subtotal": 6.50, "created_at": "2026-06-13T15:52:26.770863-04:00", "id_detalle": 108, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	cbcdfd9460525a8050386b58b1fad58bc18ab71290d5dc60358fc5999520d9fb	476c1fc583c821017bb8513572b92fd908c9ce742ade1ddb296dedf3e2e28efc	NORMAL
568	2026-06-13 15:52:26.770863-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T23:23:14.248966-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 59.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T15:52:26.770863-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 58.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	476c1fc583c821017bb8513572b92fd908c9ce742ade1ddb296dedf3e2e28efc	72583b39f2a14beaaa450cf544c1705d4722621ae51685e14da0001091130748	ALTA
569	2026-06-13 15:52:26.770863-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-13T15:52:26.770863-04:00", "cantidad": 1.00, "referencia": "52ba9653-6aa9-463c-aac0-a43dc059cb66", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 58.00, "id_movimiento": 108, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 59.00}	::1	\N	72583b39f2a14beaaa450cf544c1705d4722621ae51685e14da0001091130748	ed258f695eff0094c0ff6fd87c04a2ef3c39db53f386fbdf497659391ec0e02a	ALTA
570	2026-06-13 15:52:26.770863-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	52ba9653-6aa9-463c-aac0-a43dc059cb66	\N	{"cantidad": 1.00, "id_venta": "52ba9653-6aa9-463c-aac0-a43dc059cb66", "subtotal": 16.00, "created_at": "2026-06-13T15:52:26.770863-04:00", "id_detalle": 109, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	ed258f695eff0094c0ff6fd87c04a2ef3c39db53f386fbdf497659391ec0e02a	21ced492b3d107b68f7c3ec1e0b1eb48144399a4a0e816cd9a17512de878c8f8	NORMAL
571	2026-06-13 15:52:26.770863-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T23:17:45.042809-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 64.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-13T15:52:26.770863-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 63.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	21ced492b3d107b68f7c3ec1e0b1eb48144399a4a0e816cd9a17512de878c8f8	4b1b5f93580eb0af7c2437075e5636baa61fd30cef34c7f8d43489549dbd35ff	ALTA
572	2026-06-13 15:52:26.770863-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-13T15:52:26.770863-04:00", "cantidad": 1.00, "referencia": "52ba9653-6aa9-463c-aac0-a43dc059cb66", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 63.00, "id_movimiento": 109, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 64.00}	::1	\N	4b1b5f93580eb0af7c2437075e5636baa61fd30cef34c7f8d43489549dbd35ff	7fc23a1639508f75836b8166800111a5dede34d174d37cd9b23508dc8b6a59a4	ALTA
573	2026-06-13 15:52:26.770863-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	52ba9653-6aa9-463c-aac0-a43dc059cb66	{"fecha": "2026-06-13T15:52:26.770863-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "52ba9653-6aa9-463c-aac0-a43dc059cb66", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T15:52:26.770863-04:00", "id_cliente": null, "updated_at": "2026-06-13T15:52:26.770863-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-13T15:52:26.770863-04:00", "total": 22.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "52ba9653-6aa9-463c-aac0-a43dc059cb66", "impuesto": 2.93, "subtotal": 22.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T15:52:26.770863-04:00", "id_cliente": null, "updated_at": "2026-06-13T15:52:26.770863-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	7fc23a1639508f75836b8166800111a5dede34d174d37cd9b23508dc8b6a59a4	3adbf864ab3e2cdaa3d3a82409a75239e89a487545aa0b0f9d96747a4f0ffc0b	ALTA
574	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	\N	{"fecha": "2026-06-13T15:52:56.530564-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T15:52:56.530564-04:00", "id_cliente": null, "updated_at": "2026-06-13T15:52:56.530564-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	3adbf864ab3e2cdaa3d3a82409a75239e89a487545aa0b0f9d96747a4f0ffc0b	09a6470ad21ede89ff454b60941d25482685c070e77c42b727b799fb55ad2cb3	ALTA
576	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-12T23:23:14.248966-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 69.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T15:52:56.530564-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 68.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	b79050e898de4f4b49de7222467472acdb52345f9bb9db487d6320f917d3deed	ecee231741d4bbc33dd5bfbd56b57dd2d12092b28f2dae04d69fd17aab477b97	ALTA
577	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-13T15:52:56.530564-04:00", "cantidad": 1.00, "referencia": "5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 68.00, "id_movimiento": 110, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 69.00}	::1	\N	ecee231741d4bbc33dd5bfbd56b57dd2d12092b28f2dae04d69fd17aab477b97	998697203d144f3fc351edd52f62830eae3b1734992bfbbb0e63c899252ab4b2	ALTA
578	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	\N	{"cantidad": 1.00, "id_venta": "5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe", "subtotal": 6.50, "created_at": "2026-06-13T15:52:56.530564-04:00", "id_detalle": 111, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	998697203d144f3fc351edd52f62830eae3b1734992bfbbb0e63c899252ab4b2	31b0d4d66220eaa431bc0dcc08b44cce8613dd713b237216b2dee2468cd90b48	NORMAL
579	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T15:52:26.770863-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 58.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T15:52:56.530564-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 57.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	31b0d4d66220eaa431bc0dcc08b44cce8613dd713b237216b2dee2468cd90b48	47ec4deea96e27ca6001e4a4c46f9749baa0452879254726851e8424ecbaee7c	ALTA
580	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-13T15:52:56.530564-04:00", "cantidad": 1.00, "referencia": "5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 57.00, "id_movimiento": 111, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 58.00}	::1	\N	47ec4deea96e27ca6001e4a4c46f9749baa0452879254726851e8424ecbaee7c	2e1bfe5284e202ff4e116c539d9f2f9c8a7daecf81b100c14084a21beaedb7b6	ALTA
581	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	\N	{"cantidad": 1.00, "id_venta": "5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe", "subtotal": 0.70, "created_at": "2026-06-13T15:52:56.530564-04:00", "id_detalle": 112, "id_producto": 18, "precio_unitario": 0.70}	::1	\N	2e1bfe5284e202ff4e116c539d9f2f9c8a7daecf81b100c14084a21beaedb7b6	334b7683d2bb19039452ebf3da3939c37930c166057fffed4c14f1f746e31ff4	NORMAL
582	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	18	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-12T23:23:14.248966-04:00", "id_producto": 18, "id_sucursal": 1, "stock_actual": 77.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-13T15:52:56.530564-04:00", "id_producto": 18, "id_sucursal": 1, "stock_actual": 76.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	334b7683d2bb19039452ebf3da3939c37930c166057fffed4c14f1f746e31ff4	59ab90edaf731bddbb8af1e61f1b801e76a727477383c884c3dc3e8e017a81c0	ALTA
583	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	18	\N	{"tipo": "VENTA", "fecha": "2026-06-13T15:52:56.530564-04:00", "cantidad": 1.00, "referencia": "5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe", "descripcion": "Salida automática por venta", "id_producto": 18, "id_sucursal": 1, "stock_nuevo": 76.00, "id_movimiento": 112, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 77.00}	::1	\N	59ab90edaf731bddbb8af1e61f1b801e76a727477383c884c3dc3e8e017a81c0	f8c4f71d73b08cf12c28dd51acffb7f967b14f9f2cc585ee878b01e5600d5c7a	ALTA
584	2026-06-13 15:52:56.530564-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe	{"fecha": "2026-06-13T15:52:56.530564-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T15:52:56.530564-04:00", "id_cliente": null, "updated_at": "2026-06-13T15:52:56.530564-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-13T15:52:56.530564-04:00", "total": 12.20, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "5f15c5c1-bd41-4e2e-85bf-ecc73ab023fe", "impuesto": 1.59, "subtotal": 12.20, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T15:52:56.530564-04:00", "id_cliente": null, "updated_at": "2026-06-13T15:52:56.530564-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	f8c4f71d73b08cf12c28dd51acffb7f967b14f9f2cc585ee878b01e5600d5c7a	963928601195f69e06ab82a2504d6e8e2e5dc8d63a445f98e7c02473cb5fe34a	ALTA
585	2026-06-13 15:53:27.911597-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T15:51:36.028166-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T15:51:36.028166-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T15:53:27.911597-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T15:53:27.911597-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	963928601195f69e06ab82a2504d6e8e2e5dc8d63a445f98e7c02473cb5fe34a	f6a4a9aa80ce6722bb1904c39ec1b9c5b951091c580430303b066a281e21d977	ALTA
586	2026-06-13 15:54:16.824987-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T15:53:27.911597-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T15:53:27.911597-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T15:54:16.824987-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T15:54:16.824987-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	f6a4a9aa80ce6722bb1904c39ec1b9c5b951091c580430303b066a281e21d977	3053eb0490e87d62fba363f0d0a3c3f6360a3f35b4669d17c770a9750acac6f5	ALTA
587	2026-06-13 15:56:23.411431-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	8bb51c66-7b65-4b6e-8412-e548133f3e4a	{"activo": true, "id_rol": 4, "username": "cajero_sur", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-12T20:02:08.423585-04:00", "id_sucursal": 2, "last_login_at": "2026-06-12T20:02:08.423585-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_sur", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "8bb51c66-7b65-4b6e-8412-e548133f3e4a", "updated_at": "2026-06-13T15:56:23.411431-04:00", "id_sucursal": 2, "last_login_at": "2026-06-13T15:56:23.411431-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Zona Sur", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	3053eb0490e87d62fba363f0d0a3c3f6360a3f35b4669d17c770a9750acac6f5	fda2b73c665b3f17e85105d021da33826b442700b6bd78c88acaa08c77d2f1e3	ALTA
588	2026-06-13 15:58:27.366254-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T15:54:16.824987-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T15:54:16.824987-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T15:58:27.366254-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T15:58:27.366254-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	fda2b73c665b3f17e85105d021da33826b442700b6bd78c88acaa08c77d2f1e3	fd8acbea4121037a319c6c8d63cccc9e18374f576bbb7c28b2777f5e23767d03	ALTA
589	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	7e39dde2-4809-4992-857c-03d9b3e91043	\N	{"fecha": "2026-06-13T15:59:03.589662-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "7e39dde2-4809-4992-857c-03d9b3e91043", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T15:59:03.589662-04:00", "id_cliente": null, "updated_at": "2026-06-13T15:59:03.589662-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	::1	\N	fd8acbea4121037a319c6c8d63cccc9e18374f576bbb7c28b2777f5e23767d03	1aaf7a9421152da8cdd3dcb3928d68d4934e72deb00804703aa792311c902186	ALTA
590	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	7e39dde2-4809-4992-857c-03d9b3e91043	\N	{"cantidad": 1.00, "id_venta": "7e39dde2-4809-4992-857c-03d9b3e91043", "subtotal": 16.00, "created_at": "2026-06-13T15:59:03.589662-04:00", "id_detalle": 113, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	1aaf7a9421152da8cdd3dcb3928d68d4934e72deb00804703aa792311c902186	2afa745ec53b341980b96e0aba7bf1220fd7a70e8ae2c2ba5172951e3e2b423b	NORMAL
591	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-13T15:52:26.770863-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 63.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-13T15:59:03.589662-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 62.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	2afa745ec53b341980b96e0aba7bf1220fd7a70e8ae2c2ba5172951e3e2b423b	686d6c3a05a7ebbbc5669c8d8887d85d6e87345f873aa6bd6d73f932737fc19c	ALTA
592	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-13T15:59:03.589662-04:00", "cantidad": 1.00, "referencia": "7e39dde2-4809-4992-857c-03d9b3e91043", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 62.00, "id_movimiento": 113, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 63.00}	::1	\N	686d6c3a05a7ebbbc5669c8d8887d85d6e87345f873aa6bd6d73f932737fc19c	d65e90548a1ba80607476b2f5cd528c2371aed134af307a031bbad5515160a1b	ALTA
593	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	7e39dde2-4809-4992-857c-03d9b3e91043	\N	{"cantidad": 1.00, "id_venta": "7e39dde2-4809-4992-857c-03d9b3e91043", "subtotal": 6.50, "created_at": "2026-06-13T15:59:03.589662-04:00", "id_detalle": 114, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	d65e90548a1ba80607476b2f5cd528c2371aed134af307a031bbad5515160a1b	ac281f70d05d935022ae68e047b1cfc84044db566d54399d016bf41132c885e3	NORMAL
594	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T15:52:56.530564-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 57.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T15:59:03.589662-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 56.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	ac281f70d05d935022ae68e047b1cfc84044db566d54399d016bf41132c885e3	d27966affaa26291a2d3a7da4bc575a372dbf3e9b762b8b36a0cd4fcac542c47	ALTA
595	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-13T15:59:03.589662-04:00", "cantidad": 1.00, "referencia": "7e39dde2-4809-4992-857c-03d9b3e91043", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 56.00, "id_movimiento": 114, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 57.00}	::1	\N	d27966affaa26291a2d3a7da4bc575a372dbf3e9b762b8b36a0cd4fcac542c47	c03851d7366c275f709a9284998bf9096ec810d6c47c6fb04952a4e5dd83fe09	ALTA
596	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	7e39dde2-4809-4992-857c-03d9b3e91043	\N	{"cantidad": 1.00, "id_venta": "7e39dde2-4809-4992-857c-03d9b3e91043", "subtotal": 5.00, "created_at": "2026-06-13T15:59:03.589662-04:00", "id_detalle": 115, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	c03851d7366c275f709a9284998bf9096ec810d6c47c6fb04952a4e5dd83fe09	9f257fdc84f4a1ef0c549a0e9312d5854b887f52220033dcba5d177c2343dd8a	NORMAL
597	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T15:52:56.530564-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 68.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T15:59:03.589662-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 67.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	9f257fdc84f4a1ef0c549a0e9312d5854b887f52220033dcba5d177c2343dd8a	f4021709e58460053c8f5e6463f3e0207dae72a5064fec63f3167d57bfaca62f	ALTA
598	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-13T15:59:03.589662-04:00", "cantidad": 1.00, "referencia": "7e39dde2-4809-4992-857c-03d9b3e91043", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 67.00, "id_movimiento": 115, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 68.00}	::1	\N	f4021709e58460053c8f5e6463f3e0207dae72a5064fec63f3167d57bfaca62f	d72b0c7e48e6feee3416d60454f26132afd5054b39871fef6da11f9f807b19d7	ALTA
599	2026-06-13 15:59:03.589662-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	7e39dde2-4809-4992-857c-03d9b3e91043	{"fecha": "2026-06-13T15:59:03.589662-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "7e39dde2-4809-4992-857c-03d9b3e91043", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T15:59:03.589662-04:00", "id_cliente": null, "updated_at": "2026-06-13T15:59:03.589662-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	{"fecha": "2026-06-13T15:59:03.589662-04:00", "total": 27.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "7e39dde2-4809-4992-857c-03d9b3e91043", "impuesto": 3.58, "subtotal": 27.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T15:59:03.589662-04:00", "id_cliente": null, "updated_at": "2026-06-13T15:59:03.589662-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	::1	\N	d72b0c7e48e6feee3416d60454f26132afd5054b39871fef6da11f9f807b19d7	68abe2cab5990bcba47a9cc666ef877dc0acad00a3ac3b8d7d6de5d61f753cfe	ALTA
600	2026-06-13 16:07:31.639383-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T15:58:27.366254-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T15:58:27.366254-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T16:07:31.639383-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T16:07:31.639383-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	68abe2cab5990bcba47a9cc666ef877dc0acad00a3ac3b8d7d6de5d61f753cfe	b2d91e905e8c8141457c4e9168ebde25db60a3f37b67929bbbd75e5a43906041	ALTA
601	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	759f4f61-080d-443b-aa82-995590bfc1d9	\N	{"fecha": "2026-06-13T16:07:58.268597-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "759f4f61-080d-443b-aa82-995590bfc1d9", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T16:07:58.268597-04:00", "id_cliente": null, "updated_at": "2026-06-13T16:07:58.268597-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	::1	\N	b2d91e905e8c8141457c4e9168ebde25db60a3f37b67929bbbd75e5a43906041	9bfbd82ffc6ac60532bbecccbb8ca9ed2e579ccc4068813b7cdc3504302161c8	ALTA
602	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	759f4f61-080d-443b-aa82-995590bfc1d9	\N	{"cantidad": 1.00, "id_venta": "759f4f61-080d-443b-aa82-995590bfc1d9", "subtotal": 16.00, "created_at": "2026-06-13T16:07:58.268597-04:00", "id_detalle": 116, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	9bfbd82ffc6ac60532bbecccbb8ca9ed2e579ccc4068813b7cdc3504302161c8	b4c97abcd0d191c88da2ba23f92ec93a9ea93cc3c91e6c0ba949f2395d08e773	NORMAL
603	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-13T15:59:03.589662-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 62.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-13T16:07:58.268597-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 61.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	b4c97abcd0d191c88da2ba23f92ec93a9ea93cc3c91e6c0ba949f2395d08e773	9c862f215afea21eadcb7d09acb709703b005b8734241eac826f0e8ff28cb011	ALTA
604	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-13T16:07:58.268597-04:00", "cantidad": 1.00, "referencia": "759f4f61-080d-443b-aa82-995590bfc1d9", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 61.00, "id_movimiento": 116, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 62.00}	::1	\N	9c862f215afea21eadcb7d09acb709703b005b8734241eac826f0e8ff28cb011	5867b47cb56574707a05eab623dadf122afb40b5500989a3c9660ebf035cb1a6	ALTA
606	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T15:59:03.589662-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 56.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T16:07:58.268597-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 55.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	71f4d9226e253ad58ea8ba1d6a5b5bbf70014820fa519c503a4da3c4f313853c	a62cb2f57ee9c000189f397d9b091b49bac08d016d9c5f6ff2491a54725e9009	ALTA
607	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-13T16:07:58.268597-04:00", "cantidad": 1.00, "referencia": "759f4f61-080d-443b-aa82-995590bfc1d9", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 55.00, "id_movimiento": 117, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 56.00}	::1	\N	a62cb2f57ee9c000189f397d9b091b49bac08d016d9c5f6ff2491a54725e9009	1b438d3388306bea54cfc9678808c6469c2b8edaf21ed71ae05d35f156499bd0	ALTA
608	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	759f4f61-080d-443b-aa82-995590bfc1d9	\N	{"cantidad": 1.00, "id_venta": "759f4f61-080d-443b-aa82-995590bfc1d9", "subtotal": 5.00, "created_at": "2026-06-13T16:07:58.268597-04:00", "id_detalle": 118, "id_producto": 19, "precio_unitario": 5.00}	::1	\N	1b438d3388306bea54cfc9678808c6469c2b8edaf21ed71ae05d35f156499bd0	3f076aab635b68366022274f944df6a123af81794060c5d163551b96452db8de	NORMAL
609	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	19	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T15:59:03.589662-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 67.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T16:07:58.268597-04:00", "id_producto": 19, "id_sucursal": 1, "stock_actual": 66.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	3f076aab635b68366022274f944df6a123af81794060c5d163551b96452db8de	2b9841d9339d8d01e7d79d1a60998cbf29d8b1c2bc3767dd5cd16ff52c49aba2	ALTA
610	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	19	\N	{"tipo": "VENTA", "fecha": "2026-06-13T16:07:58.268597-04:00", "cantidad": 1.00, "referencia": "759f4f61-080d-443b-aa82-995590bfc1d9", "descripcion": "Salida automática por venta", "id_producto": 19, "id_sucursal": 1, "stock_nuevo": 66.00, "id_movimiento": 118, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 67.00}	::1	\N	2b9841d9339d8d01e7d79d1a60998cbf29d8b1c2bc3767dd5cd16ff52c49aba2	ce6fc529b0631e41567a8667cea2615b58fd91e33b4e3b03bd6f7b41225427b8	ALTA
611	2026-06-13 16:07:58.268597-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	759f4f61-080d-443b-aa82-995590bfc1d9	{"fecha": "2026-06-13T16:07:58.268597-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "759f4f61-080d-443b-aa82-995590bfc1d9", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T16:07:58.268597-04:00", "id_cliente": null, "updated_at": "2026-06-13T16:07:58.268597-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	{"fecha": "2026-06-13T16:07:58.268597-04:00", "total": 27.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "759f4f61-080d-443b-aa82-995590bfc1d9", "impuesto": 3.58, "subtotal": 27.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T16:07:58.268597-04:00", "id_cliente": null, "updated_at": "2026-06-13T16:07:58.268597-04:00", "id_sucursal": 1, "metodo_pago": "TARJETA", "observacion": null}	::1	\N	ce6fc529b0631e41567a8667cea2615b58fd91e33b4e3b03bd6f7b41225427b8	77003c354397d30e1461735508a05500aa66ca8a55d84d1b14ae0c4b15ce0805	ALTA
612	2026-06-13 16:08:19.554553-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T16:07:31.639383-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T16:07:31.639383-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T16:08:19.554553-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T16:07:31.639383-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 1, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	77003c354397d30e1461735508a05500aa66ca8a55d84d1b14ae0c4b15ce0805	3611cea9d6f08c9e95c260b726bc2651e088677c93544883b80609fe5ce61067	ALTA
613	2026-06-13 16:08:35.908512-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T16:08:19.554553-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T16:07:31.639383-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 1, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "updated_at": "2026-06-13T16:08:35.908512-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T16:08:35.908512-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	3611cea9d6f08c9e95c260b726bc2651e088677c93544883b80609fe5ce61067	83ae3a8ad916ef2b9638e95de5af9f17b91c5fc368b6bf2bdc2cf65e49c73ef4	ALTA
614	2026-06-13 16:09:05.1159-04	postgres	cajero_centro	CAJERO	1	app	ventas	INSERT	a3cfbfa6-177c-410e-98d6-a3b318e514d0	\N	{"fecha": "2026-06-13T16:09:05.1159-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a3cfbfa6-177c-410e-98d6-a3b318e514d0", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T16:09:05.1159-04:00", "id_cliente": null, "updated_at": "2026-06-13T16:09:05.1159-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	83ae3a8ad916ef2b9638e95de5af9f17b91c5fc368b6bf2bdc2cf65e49c73ef4	267866f346d48e2e9e3a725f566630a712369922c6bf1b1948156dc2d709e10c	ALTA
615	2026-06-13 16:09:05.1159-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	a3cfbfa6-177c-410e-98d6-a3b318e514d0	\N	{"cantidad": 1.00, "id_venta": "a3cfbfa6-177c-410e-98d6-a3b318e514d0", "subtotal": 16.00, "created_at": "2026-06-13T16:09:05.1159-04:00", "id_detalle": 119, "id_producto": 11, "precio_unitario": 16.00}	::1	\N	267866f346d48e2e9e3a725f566630a712369922c6bf1b1948156dc2d709e10c	473dd224c6b529bf663df565194927a2a146d1b11a28363ecffd0d0235b895e0	NORMAL
616	2026-06-13 16:09:05.1159-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	11	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-13T16:07:58.268597-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 61.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 5", "updated_at": "2026-06-13T16:09:05.1159-04:00", "id_producto": 11, "id_sucursal": 1, "stock_actual": 60.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	473dd224c6b529bf663df565194927a2a146d1b11a28363ecffd0d0235b895e0	e07deab36d564cdec8119cfe7919da9638d69c7669fc2577ed4039456c9e08d8	ALTA
617	2026-06-13 16:09:05.1159-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	11	\N	{"tipo": "VENTA", "fecha": "2026-06-13T16:09:05.1159-04:00", "cantidad": 1.00, "referencia": "a3cfbfa6-177c-410e-98d6-a3b318e514d0", "descripcion": "Salida automática por venta", "id_producto": 11, "id_sucursal": 1, "stock_nuevo": 60.00, "id_movimiento": 119, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 61.00}	::1	\N	e07deab36d564cdec8119cfe7919da9638d69c7669fc2577ed4039456c9e08d8	0f01c0afc7599617fb7ee0a6be86837c82a1a5cfcba34bc427aebef8839d321d	ALTA
618	2026-06-13 16:09:05.1159-04	postgres	cajero_centro	CAJERO	1	app	venta_detalle	INSERT	a3cfbfa6-177c-410e-98d6-a3b318e514d0	\N	{"cantidad": 1.00, "id_venta": "a3cfbfa6-177c-410e-98d6-a3b318e514d0", "subtotal": 6.50, "created_at": "2026-06-13T16:09:05.1159-04:00", "id_detalle": 120, "id_producto": 12, "precio_unitario": 6.50}	::1	\N	0f01c0afc7599617fb7ee0a6be86837c82a1a5cfcba34bc427aebef8839d321d	6cfc58cf5049dce8b55d637cac1b2491125ce79568b829a2a8380e4ba7e9d300	NORMAL
619	2026-06-13 16:09:05.1159-04	postgres	cajero_centro	CAJERO	1	app	inventario	UPDATE	12	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T16:07:58.268597-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 55.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	{"ubicacion": "Pasillo 6", "updated_at": "2026-06-13T16:09:05.1159-04:00", "id_producto": 12, "id_sucursal": 1, "stock_actual": 54.00, "stock_maximo": 120.00, "stock_minimo": 15.00}	::1	\N	6cfc58cf5049dce8b55d637cac1b2491125ce79568b829a2a8380e4ba7e9d300	8508b797feb1187bdfab506febc38ebbb47818c96b01f5a40514e57e2a135817	ALTA
620	2026-06-13 16:09:05.1159-04	postgres	cajero_centro	CAJERO	1	app	movimientos_inventario	INSERT	12	\N	{"tipo": "VENTA", "fecha": "2026-06-13T16:09:05.1159-04:00", "cantidad": 1.00, "referencia": "a3cfbfa6-177c-410e-98d6-a3b318e514d0", "descripcion": "Salida automática por venta", "id_producto": 12, "id_sucursal": 1, "stock_nuevo": 54.00, "id_movimiento": 120, "realizado_por": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "stock_anterior": 55.00}	::1	\N	8508b797feb1187bdfab506febc38ebbb47818c96b01f5a40514e57e2a135817	c71d584c7d43af11ec132a5e9f59053a9934174237b93892015086ab5ced5d88	ALTA
621	2026-06-13 16:09:05.1159-04	postgres	cajero_centro	CAJERO	1	app	ventas	UPDATE	a3cfbfa6-177c-410e-98d6-a3b318e514d0	{"fecha": "2026-06-13T16:09:05.1159-04:00", "total": 0.00, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a3cfbfa6-177c-410e-98d6-a3b318e514d0", "impuesto": 0.00, "subtotal": 0.00, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T16:09:05.1159-04:00", "id_cliente": null, "updated_at": "2026-06-13T16:09:05.1159-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	{"fecha": "2026-06-13T16:09:05.1159-04:00", "total": 22.50, "estado": "COMPLETADA", "id_caja": 1, "id_venta": "a3cfbfa6-177c-410e-98d6-a3b318e514d0", "impuesto": 2.93, "subtotal": 22.50, "descuento": 0.00, "id_cajero": "e22d9ff3-6c66-4800-bbc1-d510cd79cc68", "created_at": "2026-06-13T16:09:05.1159-04:00", "id_cliente": null, "updated_at": "2026-06-13T16:09:05.1159-04:00", "id_sucursal": 1, "metodo_pago": "EFECTIVO", "observacion": null}	::1	\N	c71d584c7d43af11ec132a5e9f59053a9934174237b93892015086ab5ced5d88	6ad9f6ae00c12598e1d219b16911d7364e8163f1b3d1f87cce88b0fe77e3237f	ALTA
622	2026-06-13 16:10:36.539962-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	220bcdac-89f8-4e8b-b911-75f9bbabe9ff	{"activo": true, "id_rol": 2, "username": "gerente", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "220bcdac-89f8-4e8b-b911-75f9bbabe9ff", "updated_at": "2026-06-12T16:26:00.661065-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T16:26:00.661065-04:00", "bloqueado_hasta": null, "nombre_completo": "Gerente General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 2, "username": "gerente", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "220bcdac-89f8-4e8b-b911-75f9bbabe9ff", "updated_at": "2026-06-13T16:10:36.539962-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T16:10:36.539962-04:00", "bloqueado_hasta": null, "nombre_completo": "Gerente General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	6ad9f6ae00c12598e1d219b16911d7364e8163f1b3d1f87cce88b0fe77e3237f	cb079fe9060f4b3bb4596ba465e84a7afde1689225cd5b95450b4259e34f9ada	ALTA
623	2026-06-13 16:12:14.838926-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	9f5f2051-1a46-4431-99aa-c3b44ec53811	{"activo": true, "id_rol": 4, "username": "cajero_elalto", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "9f5f2051-1a46-4431-99aa-c3b44ec53811", "updated_at": "2026-06-12T16:28:00.632724-04:00", "id_sucursal": 3, "last_login_at": "2026-06-12T16:28:00.632724-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal El Alto", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 4, "username": "cajero_elalto", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "9f5f2051-1a46-4431-99aa-c3b44ec53811", "updated_at": "2026-06-13T16:12:14.838926-04:00", "id_sucursal": 3, "last_login_at": "2026-06-13T16:12:14.838926-04:00", "bloqueado_hasta": null, "nombre_completo": "Cajero Sucursal El Alto", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	cb079fe9060f4b3bb4596ba465e84a7afde1689225cd5b95450b4259e34f9ada	fdc727d142f5429135d16887218b059f4bf82688169da201ba1e0d6cc35e2f1b	ALTA
624	2026-06-13 16:12:38.479319-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	9a733efa-12a0-4f43-a560-aebf811dc11a	{"activo": true, "id_rol": 5, "username": "almacen_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "9a733efa-12a0-4f43-a560-aebf811dc11a", "updated_at": "2026-06-12T16:28:20.609303-04:00", "id_sucursal": 1, "last_login_at": "2026-06-12T16:28:20.609303-04:00", "bloqueado_hasta": null, "nombre_completo": "Encargado de Almacén Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 5, "username": "almacen_centro", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "9a733efa-12a0-4f43-a560-aebf811dc11a", "updated_at": "2026-06-13T16:12:38.479319-04:00", "id_sucursal": 1, "last_login_at": "2026-06-13T16:12:38.479319-04:00", "bloqueado_hasta": null, "nombre_completo": "Encargado de Almacén Centro", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	fdc727d142f5429135d16887218b059f4bf82688169da201ba1e0d6cc35e2f1b	b736a4b7d3979876c66ab36afcedee7404e78050b898ae88b7e08ac92254786e	ALTA
625	2026-06-13 16:13:04.862445-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	{"activo": true, "id_rol": 6, "username": "ia_bot", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9", "updated_at": "2026-06-12T23:26:34.079059-04:00", "id_sucursal": null, "last_login_at": "2026-06-12T23:26:34.079059-04:00", "bloqueado_hasta": null, "nombre_completo": "Motor IA de Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 6, "username": "ia_bot", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9", "updated_at": "2026-06-13T16:13:04.862445-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T16:13:04.862445-04:00", "bloqueado_hasta": null, "nombre_completo": "Motor IA de Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	b736a4b7d3979876c66ab36afcedee7404e78050b898ae88b7e08ac92254786e	71eca93c12cd649cb68a04bc6139ce4b8983b6b0d305b2258d027d77444ba29f	ALTA
626	2026-06-13 16:13:37.298252-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T15:02:44.95931-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T15:02:44.95931-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T16:13:37.298252-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T16:13:37.298252-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	71eca93c12cd649cb68a04bc6139ce4b8983b6b0d305b2258d027d77444ba29f	b428930db3b8b1e9a1f58772177ea624068675c5d9e42d46a3e8c3506fa96be9	ALTA
627	2026-06-13 17:02:42.214008-04	postgres	\N	ANONIMO	\N	app	usuarios	UPDATE	d59131e8-889f-4620-a173-69299bf7ce0e	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T16:13:37.298252-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T16:13:37.298252-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	{"activo": true, "id_rol": 1, "username": "admin", "created_at": "2026-06-11T11:51:06.85233-04:00", "id_usuario": "d59131e8-889f-4620-a173-69299bf7ce0e", "updated_at": "2026-06-13T17:02:42.214008-04:00", "id_sucursal": null, "last_login_at": "2026-06-13T17:02:42.214008-04:00", "bloqueado_hasta": null, "nombre_completo": "Administrador General Supermarket", "intentos_fallidos": 0, "password_cambiado_en": "2026-06-11T11:51:06.85233-04:00", "requiere_cambio_password": false}	::1	\N	b428930db3b8b1e9a1f58772177ea624068675c5d9e42d46a3e8c3506fa96be9	6a2d74413c6d09e621802fb6f0089c19edd363cf2335f0f7ce0f407fcf291b6e	ALTA
\.


--
-- Data for Name: login_intentos; Type: TABLE DATA; Schema: audit; Owner: postgres
--

COPY audit.login_intentos (id_login, username, exito, motivo, ip, programa, fecha) FROM stdin;
1	admin	f	IP no permitida o bloqueada	127.0.0.1	pgAdmin	2026-06-11 11:51:42.115306-04
2	admin	t	Login correcto con controles empresariales	127.0.0.1	pgAdmin	2026-06-11 11:56:37.556151-04
3	admin	t	Login correcto con controles empresariales	127.0.0.1	Backend Test	2026-06-11 12:41:39.433925-04
4	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:02:40.147486-04
5	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:03:01.276049-04
6	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:23:21.075883-04
7	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:36:10.286472-04
8	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:36:36.750169-04
9	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:36:38.602283-04
10	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:14:23.349919-04
11	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:21:57.627451-04
12	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:24:49.495312-04
13	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:24:53.334347-04
14	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:26:33.40348-04
15	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:26:35.190435-04
16	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:33:10.115032-04
17	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 21:05:54.459467-04
18	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 22:32:17.457506-04
19	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 23:26:45.051914-04
20	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 08:40:57.947466-04
21	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 08:41:03.25697-04
22	admin	t	Login correcto con controles empresariales	127.0.0.1	Backend Test	2026-06-12 10:55:33.85142-04
23	admin	t	Login correcto con controles empresariales	127.0.0.1	Backend Test	2026-06-12 10:59:41.212714-04
24	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 12:07:18.11714-04
25	cajeto_sur	f	Usuario inexistente	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 15:22:29.395295-04
26	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 15:22:37.94519-04
27	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:25:15.888115-04
28	gerente	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:26:00.661065-04
29	auditor	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:26:26.814317-04
30	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:27:04.674925-04
31	cajero_sur	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:27:38.061378-04
32	cajero_elalto	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:28:00.632724-04
33	almacen_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:28:20.609303-04
34	ia_bot	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:28:47.167669-04
35	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Backend Test	2026-06-12 16:29:37.980496-04
36	cajero_sur	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:31:13.34817-04
37	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:48:03.546385-04
38	cajero_sur	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 18:52:52.076786-04
39	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 19:11:53.715041-04
40	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 19:12:42.154824-04
41	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 19:57:17.064097-04
42	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 20:01:20.523386-04
43	cajero_sur	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 20:02:08.423585-04
44	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 20:03:19.935207-04
45	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 20:03:22.616541-04
46	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Backend Test	2026-06-12 21:13:13.212924-04
47	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 21:37:17.173862-04
48	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 22:32:22.305219-04
49	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 22:38:56.912385-04
50	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 22:51:51.293096-04
51	cajero_centro	f	Fuera de horario permitido	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:12:11.298565-04
52	cajero_centro	f	Fuera de horario permitido	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:12:22.078202-04
53	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:12:40.676241-04
54	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:16:02.155609-04
55	cajero_elalto	f	Fuera de horario permitido	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:22:06.840968-04
56	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:22:15.81431-04
57	gerente	f	Fuera de horario permitido	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:25:37.559841-04
58	auditor	f	Fuera de horario permitido	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:26:06.237673-04
59	almacen_centro	f	Fuera de horario permitido	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:26:19.282617-04
60	ia_bot	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:26:34.079059-04
61	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:27:00.883263-04
62	fddf	f	Usuario inexistente	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:37:42.186158-04
63	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:42:06.268587-04
64	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:50:45.911685-04
65	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:58:22.261605-04
66	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 09:28:31.067738-04
67	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 09:44:17.895709-04
68	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 10:10:06.03852-04
69	admin	t	Login correcto con controles empresariales	127.0.0.1	Backend Test	2026-06-13 11:54:59.77671-04
70	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Backend Test	2026-06-13 11:55:07.964894-04
71	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 14:50:46.418334-04
72	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:02:44.95931-04
73	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:03:27.018944-04
74	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:51:36.028166-04
75	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:53:27.911597-04
76	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:54:16.824987-04
77	cajero_sur	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:56:23.411431-04
78	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:58:27.366254-04
79	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:07:31.639383-04
80	cajero_centro	f	Contraseña incorrecta	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:08:19.554553-04
81	cajero_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:08:35.908512-04
82	gerente	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:10:36.539962-04
83	auditor	f	Fuera de horario permitido	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:11:31.932936-04
84	auditor	f	Fuera de horario permitido	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:11:43.967839-04
85	cajero_elalto	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:12:14.838926-04
86	almacen_centro	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:12:38.479319-04
87	ia_bot	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:13:04.862445-04
88	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:13:37.298252-04
89	admin	t	Login correcto con controles empresariales	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 17:02:42.214008-04
\.


--
-- Data for Name: ambientes; Type: TABLE DATA; Schema: gov; Owner: postgres
--

COPY gov.ambientes (id_ambiente, nombre, descripcion, permite_datos_reales, requiere_tls, requiere_backup, activo, created_at) FROM stdin;
1	DESARROLLO	Ambiente para desarrollo. No debe usar datos reales.	f	f	f	t	2026-06-11 11:51:06.85233-04
2	PRUEBAS	Ambiente para validación funcional y pruebas de seguridad.	f	t	t	t	2026-06-11 11:51:06.85233-04
3	PRODUCCION	Ambiente real operativo.	t	t	t	t	2026-06-11 11:51:06.85233-04
4	RESPALDO	Ambiente para restauraciones y contingencia.	t	t	t	t	2026-06-11 11:51:06.85233-04
5	ANALITICA	Ambiente para IA, reportes y modelos externos.	t	t	t	t	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: controles_seguridad; Type: TABLE DATA; Schema: gov; Owner: postgres
--

COPY gov.controles_seguridad (id_control, codigo, categoria, nombre, descripcion, nivel_criticidad, responsable, estado, evidencia, updated_at, created_at) FROM stdin;
1	SEC-001	Red	Firewall real del servidor	Permitir conexión a PostgreSQL únicamente desde el backend, VPN o IPs autorizadas.	CRITICO	Administrador de Seguridad	PROPUESTO	Se entrega plantilla pg_hba.conf y comandos de firewall.	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
2	SEC-002	Transporte	SSL/TLS obligatorio	Toda conexión hacia PostgreSQL debe cifrarse con TLS.	CRITICO	Administrador de Seguridad	PROPUESTO	Se entrega validación de conexión SSL y plantilla postgresql.conf.	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
3	SEC-003	Secretos	Gestión externa de secretos	Las claves reales no deben almacenarse en SQL; deben venir de variables de entorno o gestor de secretos.	CRITICO	Administrador de Seguridad	IMPLEMENTADO	Se agrega registro de referencias de secretos, no valores reales.	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
4	SEC-004	Backups	Backups restaurables	Los respaldos deben probarse periódicamente mediante restauración controlada.	CRITICO	Administrador de Seguridad	IMPLEMENTADO	Se agrega bitácora de pruebas de restauración y cumplimiento.	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
5	SEC-005	Alta disponibilidad	Réplica y failover	Se debe registrar estado de réplicas y plan de conmutación ante fallos.	ALTO	Administrador de Seguridad	IMPLEMENTADO	Se agrega inventario de nodos HA y monitoreo de replicación.	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
6	SEC-006	Privacidad	Retención y anonimización	Definir cuánto tiempo se guarda cada dato y anonimizar datos personales cuando corresponda.	ALTO	Administrador de Seguridad	IMPLEMENTADO	Se agrega módulo privacy.	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
8	AI-001	IA	Modelo externo de fraude y demanda	Integrar modelos externos en Python/servicio IA para puntajes, predicciones y explicaciones.	ALTO	Administrador de Seguridad	IMPLEMENTADO	Se agrega registro de modelos, features, solicitudes y resultados externos.	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
9	MON-001	Monitoreo	Monitoreo operativo	Registrar métricas, conexiones, fallos, backups y alertas críticas.	ALTO	Administrador de Seguridad	IMPLEMENTADO	Se agrega esquema mon.	2026-06-11 11:51:06.85233-04	2026-06-11 11:51:06.85233-04
7	SEC-007	Aplicación	Protección contra SQL Injection	El backend debe usar consultas parametrizadas y nunca concatenar SQL con entradas del usuario.	CRITICO	Administrador de Seguridad	IMPLEMENTADO	Control actualizado desde CMD para validar gobierno empresarial.	2026-06-12 10:17:34.509767-04	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: versiones_base_datos; Type: TABLE DATA; Schema: gov; Owner: postgres
--

COPY gov.versiones_base_datos (id_version, version, descripcion, aplicado_por, hash_script, fecha_aplicacion) FROM stdin;
1	2.0-ultra	Anexo empresarial avanzado: monitoreo, privacidad, cumplimiento, IA externa y HA.	postgres	97603818387187c9c009f212ffb9e730193f77ed1241e05fd62a4d1455acdd8f	2026-06-11 11:51:06.85233-04
2	2.1-panel	Versión del panel empresarial con módulos app, sec, audit, ai, ops, rpt, integ, mon, privacy, qa y gov.	postgres	panel-empresarial-v2-1-demo	2026-06-11 22:08:33.241114-04
3	v1.0.2-cmd	Version registrada desde CMD	postgres	hash-demo-panel-gobierno	2026-06-12 10:17:38.940368-04
\.


--
-- Data for Name: fuentes_externas; Type: TABLE DATA; Schema: integ; Owner: postgres
--

COPY integ.fuentes_externas (id_fuente, nombre, tipo, host_seguro, base_datos, puerto, usa_ssl, activa, descripcion, created_at) FROM stdin;
1	BD Proveedores Externos	POSTGRESQL	proveedores.interno.local	proveedores_db	5432	t	t	Ejemplo para consultar precios y stock de proveedores.	2026-06-11 11:51:06.85233-04
2	BD Contabilidad	POSTGRESQL	contabilidad.interno.local	contabilidad_db	5432	t	t	Ejemplo para enviar cierres de caja y ventas diarias.	2026-06-11 11:51:06.85233-04
3	BD Sucursal Independiente	POSTGRESQL	sucursal-centro.interno.local	supermarket_centro	5432	t	t	Ejemplo si una sucursal tuviera su propia base.	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: sincronizaciones; Type: TABLE DATA; Schema: integ; Owner: postgres
--

COPY integ.sincronizaciones (id_sinc, id_fuente, modulo, iniciado_en, finalizado_en, estado, filas_leidas, filas_insertadas, filas_actualizadas, mensaje) FROM stdin;
1	1	PROVEEDORES	2026-06-11 21:06:04.733599-04	2026-06-11 21:06:04.733599-04	EXITOSO	120	30	12	Sincronización registrada desde el panel empresarial.
2	1	PROVEEDORES	2026-06-11 21:06:07.360366-04	2026-06-11 21:06:07.360366-04	EXITOSO	120	30	12	Sincronización registrada desde el panel empresarial.
3	1	VENTAS	2026-06-12 10:40:37.336957-04	2026-06-12 10:40:37.336957-04	EXITOSO	120	30	12	Sincronización registrada desde panel empresarial.
\.


--
-- Data for Name: alertas_operacionales; Type: TABLE DATA; Schema: mon; Owner: postgres
--

COPY mon.alertas_operacionales (id_alerta, fecha, tipo, severidad, mensaje, detalle, estado, atendido_por, atendido_at) FROM stdin;
\.


--
-- Data for Name: metricas_sistema; Type: TABLE DATA; Schema: mon; Owner: postgres
--

COPY mon.metricas_sistema (id_metrica, fecha, nombre, valor_numeric, valor_texto, unidad, severidad, detalle) FROM stdin;
1	2026-06-11 11:57:56.074671-04	conexiones_activas	5.0000	\N	conexiones	INFO	{}
2	2026-06-11 11:57:56.074671-04	deadlocks	0.0000	\N	eventos	INFO	{}
3	2026-06-11 11:57:56.074671-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
4	2026-06-11 11:57:56.074671-04	logins_fallidos_1h	1.0000	\N	intentos	INFO	{}
5	2026-06-11 11:57:56.074671-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
6	2026-06-11 18:35:11.212023-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
7	2026-06-11 18:35:11.212023-04	deadlocks	0.0000	\N	eventos	INFO	{}
8	2026-06-11 18:35:11.212023-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
9	2026-06-11 18:35:11.212023-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
10	2026-06-11 18:35:11.212023-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
11	2026-06-11 18:36:02.694446-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
12	2026-06-11 18:36:02.694446-04	deadlocks	0.0000	\N	eventos	INFO	{}
13	2026-06-11 18:36:02.694446-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
14	2026-06-11 18:36:02.694446-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
15	2026-06-11 18:36:02.694446-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
16	2026-06-11 18:36:14.685182-04	conexiones_activas	5.0000	\N	conexiones	INFO	{}
17	2026-06-11 18:36:14.685182-04	deadlocks	0.0000	\N	eventos	INFO	{}
18	2026-06-11 18:36:14.685182-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
19	2026-06-11 18:36:14.685182-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
20	2026-06-11 18:36:14.685182-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
21	2026-06-11 18:51:31.815853-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
22	2026-06-11 18:51:31.815853-04	deadlocks	0.0000	\N	eventos	INFO	{}
23	2026-06-11 18:51:31.815853-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
24	2026-06-11 18:51:31.815853-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
25	2026-06-11 18:51:31.815853-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
26	2026-06-11 19:03:27.528657-04	conexiones_activas	4.0000	\N	conexiones	INFO	{}
27	2026-06-11 19:03:27.528657-04	deadlocks	0.0000	\N	eventos	INFO	{}
28	2026-06-11 19:03:27.528657-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
29	2026-06-11 19:03:27.528657-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
30	2026-06-11 19:03:27.528657-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
31	2026-06-11 19:10:17.287635-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
32	2026-06-11 19:10:17.287635-04	deadlocks	0.0000	\N	eventos	INFO	{}
33	2026-06-11 19:10:17.287635-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
34	2026-06-11 19:10:17.287635-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
35	2026-06-11 19:10:17.287635-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
36	2026-06-11 19:14:38.584934-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
37	2026-06-11 19:14:38.584934-04	deadlocks	0.0000	\N	eventos	INFO	{}
38	2026-06-11 19:14:38.584934-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
39	2026-06-11 19:14:38.584934-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
40	2026-06-11 19:14:38.584934-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
41	2026-06-11 19:22:13.775301-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
42	2026-06-11 19:22:13.775301-04	deadlocks	0.0000	\N	eventos	INFO	{}
43	2026-06-11 19:22:13.775301-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
44	2026-06-11 19:22:13.775301-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
45	2026-06-11 19:22:13.775301-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
46	2026-06-11 19:22:58.260252-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
47	2026-06-11 19:22:58.260252-04	deadlocks	0.0000	\N	eventos	INFO	{}
48	2026-06-11 19:22:58.260252-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
49	2026-06-11 19:22:58.260252-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
50	2026-06-11 19:22:58.260252-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
51	2026-06-11 19:23:44.929834-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
52	2026-06-11 19:23:44.929834-04	deadlocks	0.0000	\N	eventos	INFO	{}
53	2026-06-11 19:23:44.929834-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
54	2026-06-11 19:23:44.929834-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
55	2026-06-11 19:23:44.929834-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
56	2026-06-11 19:24:57.045983-04	conexiones_activas	2.0000	\N	conexiones	INFO	{}
57	2026-06-11 19:24:57.045983-04	deadlocks	0.0000	\N	eventos	INFO	{}
58	2026-06-11 19:24:57.045983-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
59	2026-06-11 19:24:57.045983-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
60	2026-06-11 19:24:57.045983-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
61	2026-06-11 19:26:40.575553-04	conexiones_activas	3.0000	\N	conexiones	INFO	{}
62	2026-06-11 19:26:40.575553-04	deadlocks	0.0000	\N	eventos	INFO	{}
63	2026-06-11 19:26:40.575553-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
64	2026-06-11 19:26:40.575553-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
65	2026-06-11 19:26:40.575553-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
66	2026-06-11 19:33:22.531746-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
67	2026-06-11 19:33:22.531746-04	deadlocks	0.0000	\N	eventos	INFO	{}
68	2026-06-11 19:33:22.531746-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
69	2026-06-11 19:33:22.531746-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
70	2026-06-11 19:33:22.531746-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
71	2026-06-11 19:43:05.592573-04	conexiones_activas	4.0000	\N	conexiones	INFO	{}
72	2026-06-11 19:43:05.592573-04	deadlocks	0.0000	\N	eventos	INFO	{}
73	2026-06-11 19:43:05.592573-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
74	2026-06-11 19:43:05.592573-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
75	2026-06-11 19:43:05.592573-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
76	2026-06-11 19:43:21.316389-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
77	2026-06-11 19:43:21.316389-04	deadlocks	0.0000	\N	eventos	INFO	{}
78	2026-06-11 19:43:21.316389-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
79	2026-06-11 19:43:21.316389-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
80	2026-06-11 19:43:21.316389-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
81	2026-06-11 19:43:37.026248-04	conexiones_activas	3.0000	\N	conexiones	INFO	{}
82	2026-06-11 19:43:37.026248-04	deadlocks	0.0000	\N	eventos	INFO	{}
83	2026-06-11 19:43:37.026248-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
84	2026-06-11 19:43:37.026248-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
85	2026-06-11 19:43:37.026248-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
86	2026-06-11 19:46:14.68009-04	conexiones_activas	5.0000	\N	conexiones	INFO	{}
87	2026-06-11 19:46:14.68009-04	deadlocks	0.0000	\N	eventos	INFO	{}
88	2026-06-11 19:46:14.68009-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
89	2026-06-11 19:46:14.68009-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
90	2026-06-11 19:46:14.68009-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
91	2026-06-11 19:50:08.688209-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
92	2026-06-11 19:50:08.688209-04	deadlocks	0.0000	\N	eventos	INFO	{}
93	2026-06-11 19:50:08.688209-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
94	2026-06-11 19:50:08.688209-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
95	2026-06-11 19:50:08.688209-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
96	2026-06-11 19:57:25.31744-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
97	2026-06-11 19:57:25.31744-04	deadlocks	0.0000	\N	eventos	INFO	{}
98	2026-06-11 19:57:25.31744-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
99	2026-06-11 19:57:25.31744-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
100	2026-06-11 19:57:25.31744-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
101	2026-06-11 19:58:18.670119-04	conexiones_activas	5.0000	\N	conexiones	INFO	{}
102	2026-06-11 19:58:18.670119-04	deadlocks	0.0000	\N	eventos	INFO	{}
103	2026-06-11 19:58:18.670119-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
104	2026-06-11 19:58:18.670119-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
105	2026-06-11 19:58:18.670119-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
106	2026-06-11 20:05:31.135742-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
107	2026-06-11 20:05:31.135742-04	deadlocks	0.0000	\N	eventos	INFO	{}
108	2026-06-11 20:05:31.135742-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
109	2026-06-11 20:05:31.135742-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
110	2026-06-11 20:05:31.135742-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
111	2026-06-11 20:05:31.190113-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
112	2026-06-11 20:05:31.190113-04	deadlocks	0.0000	\N	eventos	INFO	{}
113	2026-06-11 20:05:31.190113-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
114	2026-06-11 20:05:31.190113-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
115	2026-06-11 20:05:31.190113-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
116	2026-06-11 20:05:33.737301-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
117	2026-06-11 20:05:33.737301-04	deadlocks	0.0000	\N	eventos	INFO	{}
118	2026-06-11 20:05:33.737301-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
119	2026-06-11 20:05:33.737301-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
120	2026-06-11 20:05:33.737301-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
121	2026-06-11 20:05:35.267265-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
122	2026-06-11 20:05:35.267265-04	deadlocks	0.0000	\N	eventos	INFO	{}
123	2026-06-11 20:05:35.267265-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
124	2026-06-11 20:05:35.267265-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
125	2026-06-11 20:05:35.267265-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
126	2026-06-11 20:05:35.318042-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
127	2026-06-11 20:05:35.318042-04	deadlocks	0.0000	\N	eventos	INFO	{}
128	2026-06-11 20:05:35.318042-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
129	2026-06-11 20:05:35.318042-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
130	2026-06-11 20:05:35.318042-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
131	2026-06-11 20:13:11.345967-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
132	2026-06-11 20:13:11.345967-04	deadlocks	0.0000	\N	eventos	INFO	{}
133	2026-06-11 20:13:11.345967-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
134	2026-06-11 20:13:11.345967-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
135	2026-06-11 20:13:11.345967-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
136	2026-06-11 20:13:13.573269-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
137	2026-06-11 20:13:13.573269-04	deadlocks	0.0000	\N	eventos	INFO	{}
138	2026-06-11 20:13:13.573269-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
139	2026-06-11 20:13:13.573269-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
140	2026-06-11 20:13:13.573269-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
141	2026-06-11 20:13:13.638066-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
142	2026-06-11 20:13:13.638066-04	deadlocks	0.0000	\N	eventos	INFO	{}
143	2026-06-11 20:13:13.638066-04	ratio_cache_hit	99.9800	\N	%	INFO	{}
144	2026-06-11 20:13:13.638066-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
145	2026-06-11 20:13:13.638066-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
146	2026-06-11 20:57:54.340075-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
147	2026-06-11 20:57:54.340075-04	deadlocks	0.0000	\N	eventos	INFO	{}
148	2026-06-11 20:57:54.340075-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
149	2026-06-11 20:57:54.340075-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
150	2026-06-11 20:57:54.340075-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
151	2026-06-11 20:57:56.253045-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
152	2026-06-11 20:57:56.253045-04	deadlocks	0.0000	\N	eventos	INFO	{}
153	2026-06-11 20:57:56.253045-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
154	2026-06-11 20:57:56.253045-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
155	2026-06-11 20:57:56.253045-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
156	2026-06-11 20:57:56.305102-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
157	2026-06-11 20:57:56.305102-04	deadlocks	0.0000	\N	eventos	INFO	{}
158	2026-06-11 20:57:56.305102-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
159	2026-06-11 20:57:56.305102-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
160	2026-06-11 20:57:56.305102-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
161	2026-06-11 21:05:58.364912-04	conexiones_activas	3.0000	\N	conexiones	INFO	{}
162	2026-06-11 21:05:58.364912-04	deadlocks	0.0000	\N	eventos	INFO	{}
163	2026-06-11 21:05:58.364912-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
164	2026-06-11 21:05:58.364912-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
165	2026-06-11 21:05:58.364912-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
166	2026-06-11 21:13:19.11785-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
167	2026-06-11 21:13:19.11785-04	deadlocks	0.0000	\N	eventos	INFO	{}
168	2026-06-11 21:13:19.11785-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
169	2026-06-11 21:13:19.11785-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
170	2026-06-11 21:13:19.11785-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
171	2026-06-11 21:13:19.186686-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
172	2026-06-11 21:13:19.186686-04	deadlocks	0.0000	\N	eventos	INFO	{}
173	2026-06-11 21:13:19.186686-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
174	2026-06-11 21:13:19.186686-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
175	2026-06-11 21:13:19.186686-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
176	2026-06-11 21:16:39.405717-04	conexiones_activas	4.0000	\N	conexiones	INFO	{}
177	2026-06-11 21:16:39.405717-04	deadlocks	0.0000	\N	eventos	INFO	{}
178	2026-06-11 21:16:39.405717-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
179	2026-06-11 21:16:39.405717-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
180	2026-06-11 21:16:39.405717-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
181	2026-06-11 21:22:39.274449-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
182	2026-06-11 21:22:39.274449-04	deadlocks	0.0000	\N	eventos	INFO	{}
183	2026-06-11 21:22:39.274449-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
184	2026-06-11 21:22:39.274449-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
185	2026-06-11 21:22:39.274449-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
186	2026-06-11 21:26:19.780806-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
187	2026-06-11 21:26:19.780806-04	deadlocks	0.0000	\N	eventos	INFO	{}
188	2026-06-11 21:26:19.780806-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
189	2026-06-11 21:26:19.780806-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
190	2026-06-11 21:26:19.780806-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
191	2026-06-11 21:26:24.28447-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
192	2026-06-11 21:26:24.28447-04	deadlocks	0.0000	\N	eventos	INFO	{}
193	2026-06-11 21:26:24.28447-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
194	2026-06-11 21:26:24.28447-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
195	2026-06-11 21:26:24.28447-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
196	2026-06-11 21:26:24.315354-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
197	2026-06-11 21:26:24.315354-04	deadlocks	0.0000	\N	eventos	INFO	{}
198	2026-06-11 21:26:24.315354-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
199	2026-06-11 21:26:24.315354-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
200	2026-06-11 21:26:24.315354-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
201	2026-06-11 21:26:31.596189-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
202	2026-06-11 21:26:31.596189-04	deadlocks	0.0000	\N	eventos	INFO	{}
203	2026-06-11 21:26:31.596189-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
204	2026-06-11 21:26:31.596189-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
205	2026-06-11 21:26:31.596189-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
206	2026-06-11 21:26:31.632461-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
207	2026-06-11 21:26:31.632461-04	deadlocks	0.0000	\N	eventos	INFO	{}
208	2026-06-11 21:26:31.632461-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
209	2026-06-11 21:26:31.632461-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
210	2026-06-11 21:26:31.632461-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
211	2026-06-11 21:26:33.000755-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
212	2026-06-11 21:26:33.000755-04	deadlocks	0.0000	\N	eventos	INFO	{}
213	2026-06-11 21:26:33.000755-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
214	2026-06-11 21:26:33.000755-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
215	2026-06-11 21:26:33.000755-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
216	2026-06-11 21:26:33.033398-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
217	2026-06-11 21:26:33.033398-04	deadlocks	0.0000	\N	eventos	INFO	{}
218	2026-06-11 21:26:33.033398-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
219	2026-06-11 21:26:33.033398-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
220	2026-06-11 21:26:33.033398-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
221	2026-06-11 21:26:34.150691-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
222	2026-06-11 21:26:34.150691-04	deadlocks	0.0000	\N	eventos	INFO	{}
223	2026-06-11 21:26:34.150691-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
224	2026-06-11 21:26:34.150691-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
225	2026-06-11 21:26:34.150691-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
226	2026-06-11 21:26:34.18116-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
227	2026-06-11 21:26:34.18116-04	deadlocks	0.0000	\N	eventos	INFO	{}
228	2026-06-11 21:26:34.18116-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
229	2026-06-11 21:26:34.18116-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
230	2026-06-11 21:26:34.18116-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
231	2026-06-11 21:28:14.42908-04	conexiones_activas	4.0000	\N	conexiones	INFO	{}
232	2026-06-11 21:28:14.42908-04	deadlocks	0.0000	\N	eventos	INFO	{}
233	2026-06-11 21:28:14.42908-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
234	2026-06-11 21:28:14.42908-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
235	2026-06-11 21:28:14.42908-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
236	2026-06-11 21:28:14.474636-04	conexiones_activas	4.0000	\N	conexiones	INFO	{}
237	2026-06-11 21:28:14.474636-04	deadlocks	0.0000	\N	eventos	INFO	{}
238	2026-06-11 21:28:14.474636-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
239	2026-06-11 21:28:14.474636-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
240	2026-06-11 21:28:14.474636-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
241	2026-06-11 21:28:16.641829-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
242	2026-06-11 21:28:16.641829-04	deadlocks	0.0000	\N	eventos	INFO	{}
243	2026-06-11 21:28:16.641829-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
244	2026-06-11 21:28:16.641829-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
245	2026-06-11 21:28:16.641829-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
246	2026-06-11 21:28:31.718864-04	conexiones_activas	5.0000	\N	conexiones	INFO	{}
247	2026-06-11 21:28:31.718864-04	deadlocks	0.0000	\N	eventos	INFO	{}
248	2026-06-11 21:28:31.718864-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
249	2026-06-11 21:28:31.718864-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
250	2026-06-11 21:28:31.718864-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
251	2026-06-11 21:28:36.795665-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
252	2026-06-11 21:28:36.795665-04	deadlocks	0.0000	\N	eventos	INFO	{}
253	2026-06-11 21:28:36.795665-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
254	2026-06-11 21:28:36.795665-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
255	2026-06-11 21:28:36.795665-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
256	2026-06-11 21:28:36.851659-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
257	2026-06-11 21:28:36.851659-04	deadlocks	0.0000	\N	eventos	INFO	{}
258	2026-06-11 21:28:36.851659-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
259	2026-06-11 21:28:36.851659-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
260	2026-06-11 21:28:36.851659-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
261	2026-06-11 21:28:39.755664-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
262	2026-06-11 21:28:39.755664-04	deadlocks	0.0000	\N	eventos	INFO	{}
263	2026-06-11 21:28:39.755664-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
264	2026-06-11 21:28:39.755664-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
265	2026-06-11 21:28:39.755664-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
266	2026-06-11 21:28:39.781281-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
267	2026-06-11 21:28:39.781281-04	deadlocks	0.0000	\N	eventos	INFO	{}
268	2026-06-11 21:28:39.781281-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
269	2026-06-11 21:28:39.781281-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
270	2026-06-11 21:28:39.781281-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
271	2026-06-11 21:37:44.521791-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
272	2026-06-11 21:37:44.521791-04	deadlocks	0.0000	\N	eventos	INFO	{}
273	2026-06-11 21:37:44.521791-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
274	2026-06-11 21:37:44.521791-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
275	2026-06-11 21:37:44.521791-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
276	2026-06-11 21:38:10.720493-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
277	2026-06-11 21:38:10.720493-04	deadlocks	0.0000	\N	eventos	INFO	{}
278	2026-06-11 21:38:10.720493-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
279	2026-06-11 21:38:10.720493-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
280	2026-06-11 21:38:10.720493-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
281	2026-06-11 21:38:10.774845-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
282	2026-06-11 21:38:10.774845-04	deadlocks	0.0000	\N	eventos	INFO	{}
283	2026-06-11 21:38:10.774845-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
284	2026-06-11 21:38:10.774845-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
285	2026-06-11 21:38:10.774845-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
286	2026-06-11 21:38:14.337371-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
287	2026-06-11 21:38:14.337371-04	deadlocks	0.0000	\N	eventos	INFO	{}
288	2026-06-11 21:38:14.337371-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
289	2026-06-11 21:38:14.337371-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
290	2026-06-11 21:38:14.337371-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
291	2026-06-11 21:38:14.366451-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
292	2026-06-11 21:38:14.366451-04	deadlocks	0.0000	\N	eventos	INFO	{}
293	2026-06-11 21:38:14.366451-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
294	2026-06-11 21:38:14.366451-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
295	2026-06-11 21:38:14.366451-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
296	2026-06-11 21:38:23.191619-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
297	2026-06-11 21:38:23.191619-04	deadlocks	0.0000	\N	eventos	INFO	{}
298	2026-06-11 21:38:23.191619-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
299	2026-06-11 21:38:23.191619-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
300	2026-06-11 21:38:23.191619-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
301	2026-06-11 21:38:23.24012-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
302	2026-06-11 21:38:23.24012-04	deadlocks	0.0000	\N	eventos	INFO	{}
303	2026-06-11 21:38:23.24012-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
304	2026-06-11 21:38:23.24012-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
305	2026-06-11 21:38:23.24012-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
306	2026-06-11 21:38:24.350388-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
307	2026-06-11 21:38:24.350388-04	deadlocks	0.0000	\N	eventos	INFO	{}
308	2026-06-11 21:38:24.350388-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
309	2026-06-11 21:38:24.350388-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
310	2026-06-11 21:38:24.350388-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
311	2026-06-11 21:38:24.385561-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
312	2026-06-11 21:38:24.385561-04	deadlocks	0.0000	\N	eventos	INFO	{}
313	2026-06-11 21:38:24.385561-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
314	2026-06-11 21:38:24.385561-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
315	2026-06-11 21:38:24.385561-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
316	2026-06-11 21:39:10.961295-04	conexiones_activas	5.0000	\N	conexiones	INFO	{}
317	2026-06-11 21:39:10.961295-04	deadlocks	0.0000	\N	eventos	INFO	{}
318	2026-06-11 21:39:10.961295-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
319	2026-06-11 21:39:10.961295-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
320	2026-06-11 21:39:10.961295-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
321	2026-06-11 21:39:16.51417-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
322	2026-06-11 21:39:16.51417-04	deadlocks	0.0000	\N	eventos	INFO	{}
323	2026-06-11 21:39:16.51417-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
324	2026-06-11 21:39:16.51417-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
325	2026-06-11 21:39:16.51417-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
326	2026-06-11 21:39:16.560676-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
327	2026-06-11 21:39:16.560676-04	deadlocks	0.0000	\N	eventos	INFO	{}
328	2026-06-11 21:39:16.560676-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
329	2026-06-11 21:39:16.560676-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
330	2026-06-11 21:39:16.560676-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
331	2026-06-11 21:55:32.494946-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
332	2026-06-11 21:55:32.494946-04	deadlocks	0.0000	\N	eventos	INFO	{}
333	2026-06-11 21:55:32.494946-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
334	2026-06-11 21:55:32.494946-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
335	2026-06-11 21:55:32.494946-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
336	2026-06-11 22:01:52.211826-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
337	2026-06-11 22:01:52.211826-04	deadlocks	0.0000	\N	eventos	INFO	{}
338	2026-06-11 22:01:52.211826-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
339	2026-06-11 22:01:52.211826-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
340	2026-06-11 22:01:52.211826-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
341	2026-06-11 22:08:28.412371-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
342	2026-06-11 22:08:28.412371-04	deadlocks	0.0000	\N	eventos	INFO	{}
343	2026-06-11 22:08:28.412371-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
344	2026-06-11 22:08:28.412371-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
345	2026-06-11 22:08:28.412371-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
346	2026-06-11 22:15:37.839575-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
347	2026-06-11 22:15:37.839575-04	deadlocks	0.0000	\N	eventos	INFO	{}
348	2026-06-11 22:15:37.839575-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
349	2026-06-11 22:15:37.839575-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
350	2026-06-11 22:15:37.839575-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
351	2026-06-11 23:29:01.284166-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
352	2026-06-11 23:29:01.284166-04	deadlocks	0.0000	\N	eventos	INFO	{}
353	2026-06-11 23:29:01.284166-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
354	2026-06-11 23:29:01.284166-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
355	2026-06-11 23:29:01.284166-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
356	2026-06-11 23:36:02.544733-04	conexiones_activas	5.0000	\N	conexiones	INFO	{}
357	2026-06-11 23:36:02.544733-04	deadlocks	0.0000	\N	eventos	INFO	{}
358	2026-06-11 23:36:02.544733-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
359	2026-06-11 23:36:02.544733-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
360	2026-06-11 23:36:02.544733-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
361	2026-06-11 23:36:11.476737-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
362	2026-06-11 23:36:11.476737-04	deadlocks	0.0000	\N	eventos	INFO	{}
363	2026-06-11 23:36:11.476737-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
364	2026-06-11 23:36:11.476737-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
365	2026-06-11 23:36:11.476737-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
366	2026-06-11 23:36:11.532219-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
367	2026-06-11 23:36:11.532219-04	deadlocks	0.0000	\N	eventos	INFO	{}
368	2026-06-11 23:36:11.532219-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
369	2026-06-11 23:36:11.532219-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
370	2026-06-11 23:36:11.532219-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
371	2026-06-11 23:36:26.38642-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
372	2026-06-11 23:36:26.38642-04	deadlocks	0.0000	\N	eventos	INFO	{}
373	2026-06-11 23:36:26.38642-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
374	2026-06-11 23:36:26.38642-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
375	2026-06-11 23:36:26.38642-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
376	2026-06-12 00:15:51.086311-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
377	2026-06-12 00:15:51.086311-04	deadlocks	0.0000	\N	eventos	INFO	{}
378	2026-06-12 00:15:51.086311-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
379	2026-06-12 00:15:51.086311-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
380	2026-06-12 00:15:51.086311-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
381	2026-06-12 00:16:12.105962-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
382	2026-06-12 00:16:12.105962-04	deadlocks	0.0000	\N	eventos	INFO	{}
383	2026-06-12 00:16:12.105962-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
384	2026-06-12 00:16:12.105962-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
385	2026-06-12 00:16:12.105962-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
386	2026-06-12 00:16:12.166043-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
387	2026-06-12 00:16:12.166043-04	deadlocks	0.0000	\N	eventos	INFO	{}
388	2026-06-12 00:16:12.166043-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
389	2026-06-12 00:16:12.166043-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
390	2026-06-12 00:16:12.166043-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
391	2026-06-12 00:20:43.919864-04	conexiones_activas	5.0000	\N	conexiones	INFO	{}
392	2026-06-12 00:20:43.919864-04	deadlocks	0.0000	\N	eventos	INFO	{}
393	2026-06-12 00:20:43.919864-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
394	2026-06-12 00:20:43.919864-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
395	2026-06-12 00:20:43.919864-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
396	2026-06-12 08:41:07.778988-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
397	2026-06-12 08:41:07.778988-04	deadlocks	0.0000	\N	eventos	INFO	{}
398	2026-06-12 08:41:07.778988-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
399	2026-06-12 08:41:07.778988-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
400	2026-06-12 08:41:07.778988-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
401	2026-06-12 08:41:18.7042-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
402	2026-06-12 08:41:18.7042-04	deadlocks	0.0000	\N	eventos	INFO	{}
403	2026-06-12 08:41:18.7042-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
404	2026-06-12 08:41:18.7042-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
405	2026-06-12 08:41:18.7042-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
406	2026-06-12 08:41:18.766995-04	conexiones_activas	9.0000	\N	conexiones	INFO	{}
407	2026-06-12 08:41:18.766995-04	deadlocks	0.0000	\N	eventos	INFO	{}
408	2026-06-12 08:41:18.766995-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
409	2026-06-12 08:41:18.766995-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
410	2026-06-12 08:41:18.766995-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
411	2026-06-12 08:41:27.071997-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
412	2026-06-12 08:41:27.071997-04	deadlocks	0.0000	\N	eventos	INFO	{}
413	2026-06-12 08:41:27.071997-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
414	2026-06-12 08:41:27.071997-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
415	2026-06-12 08:41:27.071997-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
416	2026-06-12 08:41:27.127021-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
417	2026-06-12 08:41:27.127021-04	deadlocks	0.0000	\N	eventos	INFO	{}
418	2026-06-12 08:41:27.127021-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
419	2026-06-12 08:41:27.127021-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
420	2026-06-12 08:41:27.127021-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
421	2026-06-12 08:41:29.546036-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
422	2026-06-12 08:41:29.546036-04	deadlocks	0.0000	\N	eventos	INFO	{}
423	2026-06-12 08:41:29.546036-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
424	2026-06-12 08:41:29.546036-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
425	2026-06-12 08:41:29.546036-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
426	2026-06-12 08:41:29.618525-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
427	2026-06-12 08:41:29.618525-04	deadlocks	0.0000	\N	eventos	INFO	{}
428	2026-06-12 08:41:29.618525-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
429	2026-06-12 08:41:29.618525-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
430	2026-06-12 08:41:29.618525-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
431	2026-06-12 09:08:12.208409-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
432	2026-06-12 09:08:12.208409-04	deadlocks	0.0000	\N	eventos	INFO	{}
433	2026-06-12 09:08:12.208409-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
434	2026-06-12 09:08:12.208409-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
435	2026-06-12 09:08:12.208409-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
436	2026-06-12 09:12:15.745342-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
437	2026-06-12 09:12:15.745342-04	deadlocks	0.0000	\N	eventos	INFO	{}
438	2026-06-12 09:12:15.745342-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
439	2026-06-12 09:12:15.745342-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
440	2026-06-12 09:12:15.745342-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
441	2026-06-12 09:14:12.986401-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
442	2026-06-12 09:14:12.986401-04	deadlocks	0.0000	\N	eventos	INFO	{}
443	2026-06-12 09:14:12.986401-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
444	2026-06-12 09:14:12.986401-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
445	2026-06-12 09:14:12.986401-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
446	2026-06-12 09:23:55.918484-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
447	2026-06-12 09:23:55.918484-04	deadlocks	0.0000	\N	eventos	INFO	{}
448	2026-06-12 09:23:55.918484-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
449	2026-06-12 09:23:55.918484-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
450	2026-06-12 09:23:55.918484-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
451	2026-06-12 09:26:09.461705-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
452	2026-06-12 09:26:09.461705-04	deadlocks	0.0000	\N	eventos	INFO	{}
453	2026-06-12 09:26:09.461705-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
454	2026-06-12 09:26:09.461705-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
455	2026-06-12 09:26:09.461705-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
456	2026-06-12 09:32:27.63615-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
457	2026-06-12 09:32:27.63615-04	deadlocks	0.0000	\N	eventos	INFO	{}
458	2026-06-12 09:32:27.63615-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
459	2026-06-12 09:32:27.63615-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
460	2026-06-12 09:32:27.63615-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
461	2026-06-12 09:41:04.81963-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
462	2026-06-12 09:41:04.81963-04	deadlocks	0.0000	\N	eventos	INFO	{}
463	2026-06-12 09:41:04.81963-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
464	2026-06-12 09:41:04.81963-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
465	2026-06-12 09:41:04.81963-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
466	2026-06-12 09:49:18.287506-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
467	2026-06-12 09:49:18.287506-04	deadlocks	0.0000	\N	eventos	INFO	{}
468	2026-06-12 09:49:18.287506-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
469	2026-06-12 09:49:18.287506-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
470	2026-06-12 09:49:18.287506-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
471	2026-06-12 09:49:21.706575-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
472	2026-06-12 09:49:21.706575-04	deadlocks	0.0000	\N	eventos	INFO	{}
473	2026-06-12 09:49:21.706575-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
474	2026-06-12 09:49:21.706575-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
475	2026-06-12 09:49:21.706575-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
476	2026-06-12 09:49:21.744003-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
477	2026-06-12 09:49:21.744003-04	deadlocks	0.0000	\N	eventos	INFO	{}
478	2026-06-12 09:49:21.744003-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
479	2026-06-12 09:49:21.744003-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
480	2026-06-12 09:49:21.744003-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
481	2026-06-12 09:49:21.805208-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
482	2026-06-12 09:49:21.805208-04	deadlocks	0.0000	\N	eventos	INFO	{}
483	2026-06-12 09:49:21.805208-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
484	2026-06-12 09:49:21.805208-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
485	2026-06-12 09:49:21.805208-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
486	2026-06-12 09:49:21.841465-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
487	2026-06-12 09:49:21.841465-04	deadlocks	0.0000	\N	eventos	INFO	{}
488	2026-06-12 09:49:21.841465-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
489	2026-06-12 09:49:21.841465-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
490	2026-06-12 09:49:21.841465-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
491	2026-06-12 09:53:02.723953-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
492	2026-06-12 09:53:02.723953-04	deadlocks	0.0000	\N	eventos	INFO	{}
493	2026-06-12 09:53:02.723953-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
494	2026-06-12 09:53:02.723953-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
495	2026-06-12 09:53:02.723953-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
496	2026-06-12 09:53:12.287667-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
497	2026-06-12 09:53:12.287667-04	deadlocks	0.0000	\N	eventos	INFO	{}
498	2026-06-12 09:53:12.287667-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
499	2026-06-12 09:53:12.287667-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
500	2026-06-12 09:53:12.287667-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
501	2026-06-12 09:53:12.323165-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
502	2026-06-12 09:53:12.323165-04	deadlocks	0.0000	\N	eventos	INFO	{}
503	2026-06-12 09:53:12.323165-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
504	2026-06-12 09:53:12.323165-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
505	2026-06-12 09:53:12.323165-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
506	2026-06-12 09:53:12.374438-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
507	2026-06-12 09:53:12.374438-04	deadlocks	0.0000	\N	eventos	INFO	{}
508	2026-06-12 09:53:12.374438-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
509	2026-06-12 09:53:12.374438-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
510	2026-06-12 09:53:12.374438-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
511	2026-06-12 09:53:12.407048-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
512	2026-06-12 09:53:12.407048-04	deadlocks	0.0000	\N	eventos	INFO	{}
513	2026-06-12 09:53:12.407048-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
514	2026-06-12 09:53:12.407048-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
515	2026-06-12 09:53:12.407048-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
516	2026-06-12 10:01:02.076313-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
517	2026-06-12 10:01:02.076313-04	deadlocks	0.0000	\N	eventos	INFO	{}
518	2026-06-12 10:01:02.076313-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
519	2026-06-12 10:01:02.076313-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
520	2026-06-12 10:01:02.076313-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
521	2026-06-12 10:04:25.897731-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
522	2026-06-12 10:04:25.897731-04	deadlocks	0.0000	\N	eventos	INFO	{}
523	2026-06-12 10:04:25.897731-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
524	2026-06-12 10:04:25.897731-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
525	2026-06-12 10:04:25.897731-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
526	2026-06-12 10:04:30.028864-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
527	2026-06-12 10:04:30.028864-04	deadlocks	0.0000	\N	eventos	INFO	{}
528	2026-06-12 10:04:30.028864-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
529	2026-06-12 10:04:30.028864-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
530	2026-06-12 10:04:30.028864-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
531	2026-06-12 10:04:30.048401-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
532	2026-06-12 10:04:30.048401-04	deadlocks	0.0000	\N	eventos	INFO	{}
533	2026-06-12 10:04:30.048401-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
534	2026-06-12 10:04:30.048401-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
535	2026-06-12 10:04:30.048401-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
536	2026-06-12 10:04:30.100466-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
537	2026-06-12 10:04:30.100466-04	deadlocks	0.0000	\N	eventos	INFO	{}
538	2026-06-12 10:04:30.100466-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
539	2026-06-12 10:04:30.100466-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
540	2026-06-12 10:04:30.100466-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
541	2026-06-12 10:04:30.12992-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
542	2026-06-12 10:04:30.12992-04	deadlocks	0.0000	\N	eventos	INFO	{}
543	2026-06-12 10:04:30.12992-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
544	2026-06-12 10:04:30.12992-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
545	2026-06-12 10:04:30.12992-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
546	2026-06-12 10:10:39.355556-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
547	2026-06-12 10:10:39.355556-04	deadlocks	0.0000	\N	eventos	INFO	{}
548	2026-06-12 10:10:39.355556-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
549	2026-06-12 10:10:39.355556-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
550	2026-06-12 10:10:39.355556-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
551	2026-06-12 10:15:50.560733-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
552	2026-06-12 10:15:50.560733-04	deadlocks	0.0000	\N	eventos	INFO	{}
553	2026-06-12 10:15:50.560733-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
554	2026-06-12 10:15:50.560733-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
555	2026-06-12 10:15:50.560733-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
556	2026-06-12 10:18:16.513904-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
557	2026-06-12 10:18:16.513904-04	deadlocks	0.0000	\N	eventos	INFO	{}
558	2026-06-12 10:18:16.513904-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
559	2026-06-12 10:18:16.513904-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
560	2026-06-12 10:18:16.513904-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
561	2026-06-12 10:22:42.789775-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
562	2026-06-12 10:22:42.789775-04	deadlocks	0.0000	\N	eventos	INFO	{}
563	2026-06-12 10:22:42.789775-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
564	2026-06-12 10:22:42.789775-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
565	2026-06-12 10:22:42.789775-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
566	2026-06-12 10:28:11.10739-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
567	2026-06-12 10:28:11.10739-04	deadlocks	0.0000	\N	eventos	INFO	{}
568	2026-06-12 10:28:11.10739-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
569	2026-06-12 10:28:11.10739-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
570	2026-06-12 10:28:11.10739-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
571	2026-06-12 10:35:32.132672-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
572	2026-06-12 10:35:32.132672-04	deadlocks	0.0000	\N	eventos	INFO	{}
573	2026-06-12 10:35:32.132672-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
574	2026-06-12 10:35:32.132672-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
575	2026-06-12 10:35:32.132672-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
576	2026-06-12 10:41:30.821255-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
577	2026-06-12 10:41:30.821255-04	deadlocks	0.0000	\N	eventos	INFO	{}
578	2026-06-12 10:41:30.821255-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
579	2026-06-12 10:41:30.821255-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
580	2026-06-12 10:41:30.821255-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
581	2026-06-12 10:44:25.202247-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
582	2026-06-12 10:44:25.202247-04	deadlocks	0.0000	\N	eventos	INFO	{}
583	2026-06-12 10:44:25.202247-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
584	2026-06-12 10:44:25.202247-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
585	2026-06-12 10:44:25.202247-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
586	2026-06-12 10:45:14.289945-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
587	2026-06-12 10:45:14.289945-04	deadlocks	0.0000	\N	eventos	INFO	{}
588	2026-06-12 10:45:14.289945-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
589	2026-06-12 10:45:14.289945-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
590	2026-06-12 10:45:14.289945-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
591	2026-06-12 10:45:21.059397-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
592	2026-06-12 10:45:21.059397-04	deadlocks	0.0000	\N	eventos	INFO	{}
593	2026-06-12 10:45:21.059397-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
594	2026-06-12 10:45:21.059397-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
595	2026-06-12 10:45:21.059397-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
596	2026-06-12 10:45:30.694137-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
597	2026-06-12 10:45:30.694137-04	deadlocks	0.0000	\N	eventos	INFO	{}
598	2026-06-12 10:45:30.694137-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
599	2026-06-12 10:45:30.694137-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
600	2026-06-12 10:45:30.694137-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
601	2026-06-12 10:53:29.218836-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
602	2026-06-12 10:53:29.218836-04	deadlocks	0.0000	\N	eventos	INFO	{}
603	2026-06-12 10:53:29.218836-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
604	2026-06-12 10:53:29.218836-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
605	2026-06-12 10:53:29.218836-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
606	2026-06-12 11:03:55.050834-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
607	2026-06-12 11:03:55.050834-04	deadlocks	0.0000	\N	eventos	INFO	{}
608	2026-06-12 11:03:55.050834-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
609	2026-06-12 11:03:55.050834-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
610	2026-06-12 11:03:55.050834-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
611	2026-06-12 11:04:07.001766-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
612	2026-06-12 11:04:07.001766-04	deadlocks	0.0000	\N	eventos	INFO	{}
613	2026-06-12 11:04:07.001766-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
614	2026-06-12 11:04:07.001766-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
615	2026-06-12 11:04:07.001766-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
616	2026-06-12 11:10:11.568676-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
617	2026-06-12 11:10:11.568676-04	deadlocks	0.0000	\N	eventos	INFO	{}
618	2026-06-12 11:10:11.568676-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
619	2026-06-12 11:10:11.568676-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
620	2026-06-12 11:10:11.568676-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
621	2026-06-12 11:13:07.824282-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
622	2026-06-12 11:13:07.824282-04	deadlocks	0.0000	\N	eventos	INFO	{}
623	2026-06-12 11:13:07.824282-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
624	2026-06-12 11:13:07.824282-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
625	2026-06-12 11:13:07.824282-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
626	2026-06-12 11:14:55.322768-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
627	2026-06-12 11:14:55.322768-04	deadlocks	0.0000	\N	eventos	INFO	{}
628	2026-06-12 11:14:55.322768-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
629	2026-06-12 11:14:55.322768-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
630	2026-06-12 11:14:55.322768-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
631	2026-06-12 11:14:55.357543-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
632	2026-06-12 11:14:55.357543-04	deadlocks	0.0000	\N	eventos	INFO	{}
633	2026-06-12 11:14:55.357543-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
634	2026-06-12 11:14:55.357543-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
635	2026-06-12 11:14:55.357543-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
636	2026-06-12 11:14:55.422183-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
637	2026-06-12 11:14:55.422183-04	deadlocks	0.0000	\N	eventos	INFO	{}
638	2026-06-12 11:14:55.422183-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
639	2026-06-12 11:14:55.422183-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
640	2026-06-12 11:14:55.422183-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
641	2026-06-12 11:14:55.455356-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
642	2026-06-12 11:14:55.455356-04	deadlocks	0.0000	\N	eventos	INFO	{}
643	2026-06-12 11:14:55.455356-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
644	2026-06-12 11:14:55.455356-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
645	2026-06-12 11:14:55.455356-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
646	2026-06-12 11:19:43.160666-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
647	2026-06-12 11:19:43.160666-04	deadlocks	0.0000	\N	eventos	INFO	{}
648	2026-06-12 11:19:43.160666-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
649	2026-06-12 11:19:43.160666-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
650	2026-06-12 11:19:43.160666-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
651	2026-06-12 11:19:50.114157-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
652	2026-06-12 11:19:50.114157-04	deadlocks	0.0000	\N	eventos	INFO	{}
653	2026-06-12 11:19:50.114157-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
654	2026-06-12 11:19:50.114157-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
655	2026-06-12 11:19:50.114157-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
656	2026-06-12 11:19:50.140368-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
657	2026-06-12 11:19:50.140368-04	deadlocks	0.0000	\N	eventos	INFO	{}
658	2026-06-12 11:19:50.140368-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
659	2026-06-12 11:19:50.140368-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
660	2026-06-12 11:19:50.140368-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
661	2026-06-12 11:19:50.188115-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
662	2026-06-12 11:19:50.188115-04	deadlocks	0.0000	\N	eventos	INFO	{}
663	2026-06-12 11:19:50.188115-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
664	2026-06-12 11:19:50.188115-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
665	2026-06-12 11:19:50.188115-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
666	2026-06-12 11:19:50.219473-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
667	2026-06-12 11:19:50.219473-04	deadlocks	0.0000	\N	eventos	INFO	{}
668	2026-06-12 11:19:50.219473-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
669	2026-06-12 11:19:50.219473-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
670	2026-06-12 11:19:50.219473-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
671	2026-06-12 11:21:46.199306-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
672	2026-06-12 11:21:46.199306-04	deadlocks	0.0000	\N	eventos	INFO	{}
673	2026-06-12 11:21:46.199306-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
674	2026-06-12 11:21:46.199306-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
675	2026-06-12 11:21:46.199306-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
676	2026-06-12 11:50:02.291176-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
677	2026-06-12 11:50:02.291176-04	deadlocks	0.0000	\N	eventos	INFO	{}
678	2026-06-12 11:50:02.291176-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
679	2026-06-12 11:50:02.291176-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
680	2026-06-12 11:50:02.291176-04	ips_bloqueadas_24h	1.0000	\N	ips	INFO	{}
681	2026-06-12 12:02:43.323399-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
682	2026-06-12 12:02:43.323399-04	deadlocks	0.0000	\N	eventos	INFO	{}
683	2026-06-12 12:02:43.323399-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
684	2026-06-12 12:02:43.323399-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
685	2026-06-12 12:02:43.323399-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
686	2026-06-12 12:07:24.974056-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
687	2026-06-12 12:07:24.974056-04	deadlocks	0.0000	\N	eventos	INFO	{}
688	2026-06-12 12:07:24.974056-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
689	2026-06-12 12:07:24.974056-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
690	2026-06-12 12:07:24.974056-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
691	2026-06-12 12:07:32.237175-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
692	2026-06-12 12:07:32.237175-04	deadlocks	0.0000	\N	eventos	INFO	{}
693	2026-06-12 12:07:32.237175-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
694	2026-06-12 12:07:32.237175-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
695	2026-06-12 12:07:32.237175-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
696	2026-06-12 12:07:32.265853-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
697	2026-06-12 12:07:32.265853-04	deadlocks	0.0000	\N	eventos	INFO	{}
698	2026-06-12 12:07:32.265853-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
699	2026-06-12 12:07:32.265853-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
700	2026-06-12 12:07:32.265853-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
701	2026-06-12 14:03:13.305781-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
702	2026-06-12 14:03:13.305781-04	deadlocks	0.0000	\N	eventos	INFO	{}
703	2026-06-12 14:03:13.305781-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
704	2026-06-12 14:03:13.305781-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
705	2026-06-12 14:03:13.305781-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
706	2026-06-12 16:25:20.35914-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
707	2026-06-12 16:25:20.35914-04	deadlocks	0.0000	\N	eventos	INFO	{}
708	2026-06-12 16:25:20.35914-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
709	2026-06-12 16:25:20.35914-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
710	2026-06-12 16:25:20.35914-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
711	2026-06-12 16:25:35.987457-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
712	2026-06-12 16:25:35.987457-04	deadlocks	0.0000	\N	eventos	INFO	{}
713	2026-06-12 16:25:35.987457-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
714	2026-06-12 16:25:35.987457-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
715	2026-06-12 16:25:35.987457-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
716	2026-06-12 16:25:36.043563-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
717	2026-06-12 16:25:36.043563-04	deadlocks	0.0000	\N	eventos	INFO	{}
718	2026-06-12 16:25:36.043563-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
719	2026-06-12 16:25:36.043563-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
720	2026-06-12 16:25:36.043563-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
721	2026-06-12 16:25:38.362463-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
722	2026-06-12 16:25:38.362463-04	deadlocks	0.0000	\N	eventos	INFO	{}
723	2026-06-12 16:25:38.362463-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
724	2026-06-12 16:25:38.362463-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
725	2026-06-12 16:25:38.362463-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
726	2026-06-12 16:25:38.41943-04	conexiones_activas	10.0000	\N	conexiones	INFO	{}
727	2026-06-12 16:25:38.41943-04	deadlocks	0.0000	\N	eventos	INFO	{}
728	2026-06-12 16:25:38.41943-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
729	2026-06-12 16:25:38.41943-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
730	2026-06-12 16:25:38.41943-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
731	2026-06-12 16:25:38.532832-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
732	2026-06-12 16:25:38.532832-04	deadlocks	0.0000	\N	eventos	INFO	{}
733	2026-06-12 16:25:38.532832-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
734	2026-06-12 16:25:38.532832-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
735	2026-06-12 16:25:38.532832-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
736	2026-06-12 16:25:38.570168-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
737	2026-06-12 16:25:38.570168-04	deadlocks	0.0000	\N	eventos	INFO	{}
738	2026-06-12 16:25:38.570168-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
739	2026-06-12 16:25:38.570168-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
740	2026-06-12 16:25:38.570168-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
741	2026-06-12 16:26:04.787599-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
742	2026-06-12 16:26:04.787599-04	deadlocks	0.0000	\N	eventos	INFO	{}
743	2026-06-12 16:26:04.787599-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
744	2026-06-12 16:26:04.787599-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
745	2026-06-12 16:26:04.787599-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
746	2026-06-12 16:26:12.309517-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
747	2026-06-12 16:26:12.309517-04	deadlocks	0.0000	\N	eventos	INFO	{}
748	2026-06-12 16:26:12.309517-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
749	2026-06-12 16:26:12.309517-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
750	2026-06-12 16:26:12.309517-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
751	2026-06-12 16:26:12.363438-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
752	2026-06-12 16:26:12.363438-04	deadlocks	0.0000	\N	eventos	INFO	{}
753	2026-06-12 16:26:12.363438-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
754	2026-06-12 16:26:12.363438-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
755	2026-06-12 16:26:12.363438-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
756	2026-06-12 16:26:12.437027-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
757	2026-06-12 16:26:12.437027-04	deadlocks	0.0000	\N	eventos	INFO	{}
758	2026-06-12 16:26:12.437027-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
759	2026-06-12 16:26:12.437027-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
760	2026-06-12 16:26:12.437027-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
761	2026-06-12 16:26:12.474909-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
762	2026-06-12 16:26:12.474909-04	deadlocks	0.0000	\N	eventos	INFO	{}
763	2026-06-12 16:26:12.474909-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
764	2026-06-12 16:26:12.474909-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
765	2026-06-12 16:26:12.474909-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
766	2026-06-12 16:26:12.67731-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
767	2026-06-12 16:26:12.67731-04	deadlocks	0.0000	\N	eventos	INFO	{}
768	2026-06-12 16:26:12.67731-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
769	2026-06-12 16:26:12.67731-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
770	2026-06-12 16:26:12.67731-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
771	2026-06-12 16:26:12.694495-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
772	2026-06-12 16:26:12.694495-04	deadlocks	0.0000	\N	eventos	INFO	{}
773	2026-06-12 16:26:12.694495-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
774	2026-06-12 16:26:12.694495-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
775	2026-06-12 16:26:12.694495-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
776	2026-06-12 16:26:31.230352-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
777	2026-06-12 16:26:31.230352-04	deadlocks	0.0000	\N	eventos	INFO	{}
778	2026-06-12 16:26:31.230352-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
779	2026-06-12 16:26:31.230352-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
780	2026-06-12 16:26:31.230352-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
781	2026-06-12 19:12:02.168856-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
782	2026-06-12 19:12:02.168856-04	deadlocks	0.0000	\N	eventos	INFO	{}
783	2026-06-12 19:12:02.168856-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
784	2026-06-12 19:12:02.168856-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
785	2026-06-12 19:12:02.168856-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
786	2026-06-12 20:01:26.163824-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
787	2026-06-12 20:01:26.163824-04	deadlocks	0.0000	\N	eventos	INFO	{}
788	2026-06-12 20:01:26.163824-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
789	2026-06-12 20:01:26.163824-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
790	2026-06-12 20:01:26.163824-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
791	2026-06-12 20:01:31.898109-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
792	2026-06-12 20:01:31.898109-04	deadlocks	0.0000	\N	eventos	INFO	{}
793	2026-06-12 20:01:31.898109-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
794	2026-06-12 20:01:31.898109-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
795	2026-06-12 20:01:31.898109-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
796	2026-06-12 20:01:31.953341-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
797	2026-06-12 20:01:31.953341-04	deadlocks	0.0000	\N	eventos	INFO	{}
798	2026-06-12 20:01:31.953341-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
799	2026-06-12 20:01:31.953341-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
800	2026-06-12 20:01:31.953341-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
801	2026-06-12 20:01:32.041088-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
802	2026-06-12 20:01:32.041088-04	deadlocks	0.0000	\N	eventos	INFO	{}
803	2026-06-12 20:01:32.041088-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
804	2026-06-12 20:01:32.041088-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
805	2026-06-12 20:01:32.041088-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
806	2026-06-12 20:01:32.066037-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
807	2026-06-12 20:01:32.066037-04	deadlocks	0.0000	\N	eventos	INFO	{}
808	2026-06-12 20:01:32.066037-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
809	2026-06-12 20:01:32.066037-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
810	2026-06-12 20:01:32.066037-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
811	2026-06-12 20:01:32.712012-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
812	2026-06-12 20:01:32.712012-04	deadlocks	0.0000	\N	eventos	INFO	{}
813	2026-06-12 20:01:32.712012-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
814	2026-06-12 20:01:32.712012-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
815	2026-06-12 20:01:32.712012-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
816	2026-06-12 20:01:32.77408-04	conexiones_activas	11.0000	\N	conexiones	INFO	{}
817	2026-06-12 20:01:32.77408-04	deadlocks	0.0000	\N	eventos	INFO	{}
818	2026-06-12 20:01:32.77408-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
819	2026-06-12 20:01:32.77408-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
820	2026-06-12 20:01:32.77408-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
821	2026-06-12 22:40:51.897639-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
822	2026-06-12 22:40:51.897639-04	deadlocks	0.0000	\N	eventos	INFO	{}
823	2026-06-12 22:40:51.897639-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
824	2026-06-12 22:40:51.897639-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
825	2026-06-12 22:40:51.897639-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
826	2026-06-12 22:40:55.153749-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
827	2026-06-12 22:40:55.153749-04	deadlocks	0.0000	\N	eventos	INFO	{}
828	2026-06-12 22:40:55.153749-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
829	2026-06-12 22:40:55.153749-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
830	2026-06-12 22:40:55.153749-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
831	2026-06-12 22:51:02.195479-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
832	2026-06-12 22:51:02.195479-04	deadlocks	0.0000	\N	eventos	INFO	{}
833	2026-06-12 22:51:02.195479-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
834	2026-06-12 22:51:02.195479-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
835	2026-06-12 22:51:02.195479-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
836	2026-06-12 22:51:06.563514-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
837	2026-06-12 22:51:06.563514-04	deadlocks	0.0000	\N	eventos	INFO	{}
838	2026-06-12 22:51:06.563514-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
839	2026-06-12 22:51:06.563514-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
840	2026-06-12 22:51:06.563514-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
841	2026-06-12 22:51:44.502491-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
842	2026-06-12 22:51:44.502491-04	deadlocks	0.0000	\N	eventos	INFO	{}
843	2026-06-12 22:51:44.502491-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
844	2026-06-12 22:51:44.502491-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
845	2026-06-12 22:51:44.502491-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
846	2026-06-12 22:51:54.117478-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
847	2026-06-12 22:51:54.117478-04	deadlocks	0.0000	\N	eventos	INFO	{}
848	2026-06-12 22:51:54.117478-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
849	2026-06-12 22:51:54.117478-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
850	2026-06-12 22:51:54.117478-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
851	2026-06-12 22:53:12.867287-04	conexiones_activas	5.0000	\N	conexiones	INFO	{}
852	2026-06-12 22:53:12.867287-04	deadlocks	0.0000	\N	eventos	INFO	{}
853	2026-06-12 22:53:12.867287-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
854	2026-06-12 22:53:12.867287-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
855	2026-06-12 22:53:12.867287-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
856	2026-06-12 22:53:15.453432-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
857	2026-06-12 22:53:15.453432-04	deadlocks	0.0000	\N	eventos	INFO	{}
858	2026-06-12 22:53:15.453432-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
859	2026-06-12 22:53:15.453432-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
860	2026-06-12 22:53:15.453432-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
861	2026-06-12 23:16:05.459028-04	conexiones_activas	3.0000	\N	conexiones	INFO	{}
862	2026-06-12 23:16:05.459028-04	deadlocks	0.0000	\N	eventos	INFO	{}
863	2026-06-12 23:16:05.459028-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
864	2026-06-12 23:16:05.459028-04	logins_fallidos_1h	2.0000	\N	intentos	INFO	{}
865	2026-06-12 23:16:05.459028-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
866	2026-06-12 23:24:45.812338-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
867	2026-06-12 23:24:45.812338-04	deadlocks	0.0000	\N	eventos	INFO	{}
868	2026-06-12 23:24:45.812338-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
869	2026-06-12 23:24:45.812338-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
870	2026-06-12 23:24:45.812338-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
871	2026-06-12 23:27:03.730507-04	conexiones_activas	3.0000	\N	conexiones	INFO	{}
872	2026-06-12 23:27:03.730507-04	deadlocks	0.0000	\N	eventos	INFO	{}
873	2026-06-12 23:27:03.730507-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
874	2026-06-12 23:27:03.730507-04	logins_fallidos_1h	6.0000	\N	intentos	INFO	{}
875	2026-06-12 23:27:03.730507-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
876	2026-06-12 23:32:21.516292-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
877	2026-06-12 23:32:21.516292-04	deadlocks	0.0000	\N	eventos	INFO	{}
878	2026-06-12 23:32:21.516292-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
879	2026-06-12 23:32:21.516292-04	logins_fallidos_1h	6.0000	\N	intentos	INFO	{}
880	2026-06-12 23:32:21.516292-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
881	2026-06-12 23:32:21.610719-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
882	2026-06-12 23:32:21.610719-04	deadlocks	0.0000	\N	eventos	INFO	{}
883	2026-06-12 23:32:21.610719-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
884	2026-06-12 23:32:21.610719-04	logins_fallidos_1h	6.0000	\N	intentos	INFO	{}
885	2026-06-12 23:32:21.610719-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
886	2026-06-12 23:33:51.84346-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
887	2026-06-12 23:33:51.84346-04	deadlocks	0.0000	\N	eventos	INFO	{}
888	2026-06-12 23:33:51.84346-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
889	2026-06-12 23:33:51.84346-04	logins_fallidos_1h	6.0000	\N	intentos	INFO	{}
890	2026-06-12 23:33:51.84346-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
891	2026-06-12 23:33:53.110366-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
892	2026-06-12 23:33:53.110366-04	deadlocks	0.0000	\N	eventos	INFO	{}
893	2026-06-12 23:33:53.110366-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
894	2026-06-12 23:33:53.110366-04	logins_fallidos_1h	6.0000	\N	intentos	INFO	{}
895	2026-06-12 23:33:53.110366-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
896	2026-06-12 23:33:53.212844-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
897	2026-06-12 23:33:53.212844-04	deadlocks	0.0000	\N	eventos	INFO	{}
898	2026-06-12 23:33:53.212844-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
899	2026-06-12 23:33:53.212844-04	logins_fallidos_1h	6.0000	\N	intentos	INFO	{}
900	2026-06-12 23:33:53.212844-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
901	2026-06-12 23:35:18.918794-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
902	2026-06-12 23:35:18.918794-04	deadlocks	0.0000	\N	eventos	INFO	{}
903	2026-06-12 23:35:18.918794-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
904	2026-06-12 23:35:18.918794-04	logins_fallidos_1h	6.0000	\N	intentos	INFO	{}
905	2026-06-12 23:35:18.918794-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
906	2026-06-12 23:50:49.366987-04	conexiones_activas	3.0000	\N	conexiones	INFO	{}
907	2026-06-12 23:50:49.366987-04	deadlocks	0.0000	\N	eventos	INFO	{}
908	2026-06-12 23:50:49.366987-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
909	2026-06-12 23:50:49.366987-04	logins_fallidos_1h	7.0000	\N	intentos	INFO	{}
910	2026-06-12 23:50:49.366987-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
911	2026-06-12 23:58:28.132655-04	conexiones_activas	3.0000	\N	conexiones	INFO	{}
912	2026-06-12 23:58:28.132655-04	deadlocks	0.0000	\N	eventos	INFO	{}
913	2026-06-12 23:58:28.132655-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
914	2026-06-12 23:58:28.132655-04	logins_fallidos_1h	7.0000	\N	intentos	INFO	{}
915	2026-06-12 23:58:28.132655-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
916	2026-06-12 23:58:32.637146-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
917	2026-06-12 23:58:32.637146-04	deadlocks	0.0000	\N	eventos	INFO	{}
918	2026-06-12 23:58:32.637146-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
919	2026-06-12 23:58:32.637146-04	logins_fallidos_1h	7.0000	\N	intentos	INFO	{}
920	2026-06-12 23:58:32.637146-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
921	2026-06-12 23:58:32.705711-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
922	2026-06-12 23:58:32.705711-04	deadlocks	0.0000	\N	eventos	INFO	{}
923	2026-06-12 23:58:32.705711-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
924	2026-06-12 23:58:32.705711-04	logins_fallidos_1h	7.0000	\N	intentos	INFO	{}
925	2026-06-12 23:58:32.705711-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
926	2026-06-12 23:58:36.295315-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
927	2026-06-12 23:58:36.295315-04	deadlocks	0.0000	\N	eventos	INFO	{}
928	2026-06-12 23:58:36.295315-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
929	2026-06-12 23:58:36.295315-04	logins_fallidos_1h	7.0000	\N	intentos	INFO	{}
930	2026-06-12 23:58:36.295315-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
931	2026-06-12 23:58:39.138056-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
932	2026-06-12 23:58:39.138056-04	deadlocks	0.0000	\N	eventos	INFO	{}
933	2026-06-12 23:58:39.138056-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
934	2026-06-12 23:58:39.138056-04	logins_fallidos_1h	7.0000	\N	intentos	INFO	{}
935	2026-06-12 23:58:39.138056-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
936	2026-06-12 23:58:39.228476-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
937	2026-06-12 23:58:39.228476-04	deadlocks	0.0000	\N	eventos	INFO	{}
938	2026-06-12 23:58:39.228476-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
939	2026-06-12 23:58:39.228476-04	logins_fallidos_1h	7.0000	\N	intentos	INFO	{}
940	2026-06-12 23:58:39.228476-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
941	2026-06-13 09:28:36.186558-04	conexiones_activas	2.0000	\N	conexiones	INFO	{}
942	2026-06-13 09:28:36.186558-04	deadlocks	0.0000	\N	eventos	INFO	{}
943	2026-06-13 09:28:36.186558-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
944	2026-06-13 09:28:36.186558-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
945	2026-06-13 09:28:36.186558-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
946	2026-06-13 09:43:56.084579-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
947	2026-06-13 09:43:56.084579-04	deadlocks	0.0000	\N	eventos	INFO	{}
948	2026-06-13 09:43:56.084579-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
949	2026-06-13 09:43:56.084579-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
950	2026-06-13 09:43:56.084579-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
951	2026-06-13 09:44:11.368044-04	conexiones_activas	3.0000	\N	conexiones	INFO	{}
952	2026-06-13 09:44:11.368044-04	deadlocks	0.0000	\N	eventos	INFO	{}
953	2026-06-13 09:44:11.368044-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
954	2026-06-13 09:44:11.368044-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
955	2026-06-13 09:44:11.368044-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
956	2026-06-13 09:44:22.622615-04	conexiones_activas	2.0000	\N	conexiones	INFO	{}
957	2026-06-13 09:44:22.622615-04	deadlocks	0.0000	\N	eventos	INFO	{}
958	2026-06-13 09:44:22.622615-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
959	2026-06-13 09:44:22.622615-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
960	2026-06-13 09:44:22.622615-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
961	2026-06-13 09:51:02.388698-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
962	2026-06-13 09:51:02.388698-04	deadlocks	0.0000	\N	eventos	INFO	{}
963	2026-06-13 09:51:02.388698-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
964	2026-06-13 09:51:02.388698-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
965	2026-06-13 09:51:02.388698-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
966	2026-06-13 09:51:03.199347-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
967	2026-06-13 09:51:03.199347-04	deadlocks	0.0000	\N	eventos	INFO	{}
968	2026-06-13 09:51:03.199347-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
969	2026-06-13 09:51:03.199347-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
970	2026-06-13 09:51:03.199347-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
971	2026-06-13 09:51:04.039024-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
972	2026-06-13 09:51:04.039024-04	deadlocks	0.0000	\N	eventos	INFO	{}
973	2026-06-13 09:51:04.039024-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
974	2026-06-13 09:51:04.039024-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
975	2026-06-13 09:51:04.039024-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
976	2026-06-13 10:09:57.519655-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
977	2026-06-13 10:09:57.519655-04	deadlocks	0.0000	\N	eventos	INFO	{}
978	2026-06-13 10:09:57.519655-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
979	2026-06-13 10:09:57.519655-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
980	2026-06-13 10:09:57.519655-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
981	2026-06-13 10:10:12.626106-04	conexiones_activas	2.0000	\N	conexiones	INFO	{}
982	2026-06-13 10:10:12.626106-04	deadlocks	0.0000	\N	eventos	INFO	{}
983	2026-06-13 10:10:12.626106-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
984	2026-06-13 10:10:12.626106-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
985	2026-06-13 10:10:12.626106-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
986	2026-06-13 11:55:19.263858-04	conexiones_activas	2.0000	\N	conexiones	INFO	{}
987	2026-06-13 11:55:19.263858-04	deadlocks	0.0000	\N	eventos	INFO	{}
988	2026-06-13 11:55:19.263858-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
989	2026-06-13 11:55:19.263858-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
990	2026-06-13 11:55:19.263858-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
991	2026-06-13 12:03:09.761134-04	conexiones_activas	2.0000	\N	conexiones	INFO	{}
992	2026-06-13 12:03:09.761134-04	deadlocks	0.0000	\N	eventos	INFO	{}
993	2026-06-13 12:03:09.761134-04	ratio_cache_hit	99.9900	\N	%	INFO	{}
994	2026-06-13 12:03:09.761134-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
995	2026-06-13 12:03:09.761134-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
996	2026-06-13 14:59:16.632773-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
997	2026-06-13 14:59:16.632773-04	deadlocks	0.0000	\N	eventos	INFO	{}
998	2026-06-13 14:59:16.632773-04	ratio_cache_hit	98.3700	\N	%	INFO	{}
999	2026-06-13 14:59:16.632773-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
1000	2026-06-13 14:59:16.632773-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1001	2026-06-13 15:03:07.250331-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
1002	2026-06-13 15:03:07.250331-04	deadlocks	0.0000	\N	eventos	INFO	{}
1003	2026-06-13 15:03:07.250331-04	ratio_cache_hit	98.7500	\N	%	INFO	{}
1004	2026-06-13 15:03:07.250331-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
1005	2026-06-13 15:03:07.250331-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1006	2026-06-13 15:03:14.146266-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1007	2026-06-13 15:03:14.146266-04	deadlocks	0.0000	\N	eventos	INFO	{}
1008	2026-06-13 15:03:14.146266-04	ratio_cache_hit	98.9100	\N	%	INFO	{}
1009	2026-06-13 15:03:14.146266-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
1010	2026-06-13 15:03:14.146266-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1011	2026-06-13 16:10:48.445612-04	conexiones_activas	7.0000	\N	conexiones	INFO	{}
1012	2026-06-13 16:10:48.445612-04	deadlocks	0.0000	\N	eventos	INFO	{}
1013	2026-06-13 16:10:48.445612-04	ratio_cache_hit	99.4500	\N	%	INFO	{}
1014	2026-06-13 16:10:48.445612-04	logins_fallidos_1h	1.0000	\N	intentos	INFO	{}
1015	2026-06-13 16:10:48.445612-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1016	2026-06-13 16:13:43.544414-04	conexiones_activas	4.0000	\N	conexiones	INFO	{}
1017	2026-06-13 16:13:43.544414-04	deadlocks	0.0000	\N	eventos	INFO	{}
1018	2026-06-13 16:13:43.544414-04	ratio_cache_hit	99.5400	\N	%	INFO	{}
1019	2026-06-13 16:13:43.544414-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1020	2026-06-13 16:13:43.544414-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1021	2026-06-13 16:13:50.343771-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1022	2026-06-13 16:13:50.343771-04	deadlocks	0.0000	\N	eventos	INFO	{}
1023	2026-06-13 16:13:50.343771-04	ratio_cache_hit	99.5500	\N	%	INFO	{}
1024	2026-06-13 16:13:50.343771-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1025	2026-06-13 16:13:50.343771-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1026	2026-06-13 16:13:50.409151-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1027	2026-06-13 16:13:50.409151-04	deadlocks	0.0000	\N	eventos	INFO	{}
1028	2026-06-13 16:13:50.409151-04	ratio_cache_hit	99.5500	\N	%	INFO	{}
1029	2026-06-13 16:13:50.409151-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1030	2026-06-13 16:13:50.409151-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1031	2026-06-13 16:37:54.437862-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1032	2026-06-13 16:37:54.437862-04	deadlocks	0.0000	\N	eventos	INFO	{}
1033	2026-06-13 16:37:54.437862-04	ratio_cache_hit	99.4800	\N	%	INFO	{}
1034	2026-06-13 16:37:54.437862-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1035	2026-06-13 16:37:54.437862-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1036	2026-06-13 16:51:23.085483-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1037	2026-06-13 16:51:23.085483-04	deadlocks	0.0000	\N	eventos	INFO	{}
1038	2026-06-13 16:51:23.085483-04	ratio_cache_hit	99.5800	\N	%	INFO	{}
1039	2026-06-13 16:51:23.085483-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1040	2026-06-13 16:51:23.085483-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1041	2026-06-13 16:51:43.681684-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1042	2026-06-13 16:51:43.681684-04	deadlocks	0.0000	\N	eventos	INFO	{}
1043	2026-06-13 16:51:43.681684-04	ratio_cache_hit	99.6000	\N	%	INFO	{}
1044	2026-06-13 16:51:43.681684-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1045	2026-06-13 16:51:43.681684-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1046	2026-06-13 16:51:47.89271-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1047	2026-06-13 16:51:47.89271-04	deadlocks	0.0000	\N	eventos	INFO	{}
1048	2026-06-13 16:51:47.89271-04	ratio_cache_hit	99.6200	\N	%	INFO	{}
1049	2026-06-13 16:51:47.89271-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1050	2026-06-13 16:51:47.89271-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1051	2026-06-13 16:51:47.913819-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1052	2026-06-13 16:51:47.913819-04	deadlocks	0.0000	\N	eventos	INFO	{}
1053	2026-06-13 16:51:47.913819-04	ratio_cache_hit	99.6200	\N	%	INFO	{}
1054	2026-06-13 16:51:47.913819-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1055	2026-06-13 16:51:47.913819-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1056	2026-06-13 16:51:47.971551-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1057	2026-06-13 16:51:47.971551-04	deadlocks	0.0000	\N	eventos	INFO	{}
1058	2026-06-13 16:51:47.971551-04	ratio_cache_hit	99.6200	\N	%	INFO	{}
1059	2026-06-13 16:51:47.971551-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1060	2026-06-13 16:51:47.971551-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1061	2026-06-13 16:51:48.002639-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1062	2026-06-13 16:51:48.002639-04	deadlocks	0.0000	\N	eventos	INFO	{}
1063	2026-06-13 16:51:48.002639-04	ratio_cache_hit	99.6200	\N	%	INFO	{}
1064	2026-06-13 16:51:48.002639-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1065	2026-06-13 16:51:48.002639-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1066	2026-06-13 16:51:49.835993-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1067	2026-06-13 16:51:49.835993-04	deadlocks	0.0000	\N	eventos	INFO	{}
1068	2026-06-13 16:51:49.835993-04	ratio_cache_hit	99.6200	\N	%	INFO	{}
1069	2026-06-13 16:51:49.835993-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1070	2026-06-13 16:51:49.835993-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1071	2026-06-13 16:51:49.85741-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1072	2026-06-13 16:51:49.85741-04	deadlocks	0.0000	\N	eventos	INFO	{}
1073	2026-06-13 16:51:49.85741-04	ratio_cache_hit	99.6200	\N	%	INFO	{}
1074	2026-06-13 16:51:49.85741-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1075	2026-06-13 16:51:49.85741-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1076	2026-06-13 16:51:49.900744-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1077	2026-06-13 16:51:49.900744-04	deadlocks	0.0000	\N	eventos	INFO	{}
1078	2026-06-13 16:51:49.900744-04	ratio_cache_hit	99.6200	\N	%	INFO	{}
1079	2026-06-13 16:51:49.900744-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1080	2026-06-13 16:51:49.900744-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1081	2026-06-13 16:51:49.916534-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1082	2026-06-13 16:51:49.916534-04	deadlocks	0.0000	\N	eventos	INFO	{}
1083	2026-06-13 16:51:49.916534-04	ratio_cache_hit	99.6200	\N	%	INFO	{}
1084	2026-06-13 16:51:49.916534-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1085	2026-06-13 16:51:49.916534-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1086	2026-06-13 16:54:06.68378-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1087	2026-06-13 16:54:06.68378-04	deadlocks	0.0000	\N	eventos	INFO	{}
1088	2026-06-13 16:54:06.68378-04	ratio_cache_hit	99.6400	\N	%	INFO	{}
1089	2026-06-13 16:54:06.68378-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1090	2026-06-13 16:54:06.68378-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1091	2026-06-13 16:54:06.721402-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1092	2026-06-13 16:54:06.721402-04	deadlocks	0.0000	\N	eventos	INFO	{}
1093	2026-06-13 16:54:06.721402-04	ratio_cache_hit	99.6400	\N	%	INFO	{}
1094	2026-06-13 16:54:06.721402-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1095	2026-06-13 16:54:06.721402-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1096	2026-06-13 16:54:06.769524-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1097	2026-06-13 16:54:06.769524-04	deadlocks	0.0000	\N	eventos	INFO	{}
1098	2026-06-13 16:54:06.769524-04	ratio_cache_hit	99.6400	\N	%	INFO	{}
1099	2026-06-13 16:54:06.769524-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1100	2026-06-13 16:54:06.769524-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1101	2026-06-13 16:54:06.801549-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1102	2026-06-13 16:54:06.801549-04	deadlocks	0.0000	\N	eventos	INFO	{}
1103	2026-06-13 16:54:06.801549-04	ratio_cache_hit	99.6400	\N	%	INFO	{}
1104	2026-06-13 16:54:06.801549-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1105	2026-06-13 16:54:06.801549-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1106	2026-06-13 16:54:07.423682-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1107	2026-06-13 16:54:07.423682-04	deadlocks	0.0000	\N	eventos	INFO	{}
1108	2026-06-13 16:54:07.423682-04	ratio_cache_hit	99.6500	\N	%	INFO	{}
1109	2026-06-13 16:54:07.423682-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1110	2026-06-13 16:54:07.423682-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1111	2026-06-13 16:54:07.437364-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1112	2026-06-13 16:54:07.437364-04	deadlocks	0.0000	\N	eventos	INFO	{}
1113	2026-06-13 16:54:07.437364-04	ratio_cache_hit	99.6500	\N	%	INFO	{}
1114	2026-06-13 16:54:07.437364-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1115	2026-06-13 16:54:07.437364-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1116	2026-06-13 17:01:26.067894-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1117	2026-06-13 17:01:26.067894-04	deadlocks	0.0000	\N	eventos	INFO	{}
1118	2026-06-13 17:01:26.067894-04	ratio_cache_hit	99.6600	\N	%	INFO	{}
1119	2026-06-13 17:01:26.067894-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1120	2026-06-13 17:01:26.067894-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1121	2026-06-13 17:02:06.638757-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1122	2026-06-13 17:02:06.638757-04	deadlocks	0.0000	\N	eventos	INFO	{}
1123	2026-06-13 17:02:06.638757-04	ratio_cache_hit	99.6700	\N	%	INFO	{}
1124	2026-06-13 17:02:06.638757-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1125	2026-06-13 17:02:06.638757-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1126	2026-06-13 17:02:27.066417-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
1127	2026-06-13 17:02:27.066417-04	deadlocks	0.0000	\N	eventos	INFO	{}
1128	2026-06-13 17:02:27.066417-04	ratio_cache_hit	99.6800	\N	%	INFO	{}
1129	2026-06-13 17:02:27.066417-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1130	2026-06-13 17:02:27.066417-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1131	2026-06-13 17:02:27.939785-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1132	2026-06-13 17:02:27.939785-04	deadlocks	0.0000	\N	eventos	INFO	{}
1133	2026-06-13 17:02:27.939785-04	ratio_cache_hit	99.6800	\N	%	INFO	{}
1134	2026-06-13 17:02:27.939785-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1135	2026-06-13 17:02:27.939785-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1136	2026-06-13 17:02:55.670072-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1137	2026-06-13 17:02:55.670072-04	deadlocks	0.0000	\N	eventos	INFO	{}
1138	2026-06-13 17:02:55.670072-04	ratio_cache_hit	99.7000	\N	%	INFO	{}
1139	2026-06-13 17:02:55.670072-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1140	2026-06-13 17:02:55.670072-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1141	2026-06-13 17:03:38.999446-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1142	2026-06-13 17:03:38.999446-04	deadlocks	0.0000	\N	eventos	INFO	{}
1143	2026-06-13 17:03:38.999446-04	ratio_cache_hit	99.7100	\N	%	INFO	{}
1144	2026-06-13 17:03:38.999446-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1145	2026-06-13 17:03:38.999446-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1146	2026-06-13 17:04:43.238196-04	conexiones_activas	3.0000	\N	conexiones	INFO	{}
1147	2026-06-13 17:04:43.238196-04	deadlocks	0.0000	\N	eventos	INFO	{}
1148	2026-06-13 17:04:43.238196-04	ratio_cache_hit	99.7200	\N	%	INFO	{}
1149	2026-06-13 17:04:43.238196-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1150	2026-06-13 17:04:43.238196-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1151	2026-06-13 17:04:43.981277-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1152	2026-06-13 17:04:43.981277-04	deadlocks	0.0000	\N	eventos	INFO	{}
1153	2026-06-13 17:04:43.981277-04	ratio_cache_hit	99.7200	\N	%	INFO	{}
1154	2026-06-13 17:04:43.981277-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1155	2026-06-13 17:04:43.981277-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1156	2026-06-13 17:04:44.304593-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1157	2026-06-13 17:04:44.304593-04	deadlocks	0.0000	\N	eventos	INFO	{}
1158	2026-06-13 17:04:44.304593-04	ratio_cache_hit	99.7300	\N	%	INFO	{}
1159	2026-06-13 17:04:44.304593-04	logins_fallidos_1h	3.0000	\N	intentos	INFO	{}
1160	2026-06-13 17:04:44.304593-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1161	2026-06-13 17:11:40.643429-04	conexiones_activas	6.0000	\N	conexiones	INFO	{}
1162	2026-06-13 17:11:40.643429-04	deadlocks	0.0000	\N	eventos	INFO	{}
1163	2026-06-13 17:11:40.643429-04	ratio_cache_hit	99.7400	\N	%	INFO	{}
1164	2026-06-13 17:11:40.643429-04	logins_fallidos_1h	1.0000	\N	intentos	INFO	{}
1165	2026-06-13 17:11:40.643429-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1166	2026-06-13 17:12:53.340294-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1167	2026-06-13 17:12:53.340294-04	deadlocks	0.0000	\N	eventos	INFO	{}
1168	2026-06-13 17:12:53.340294-04	ratio_cache_hit	99.7400	\N	%	INFO	{}
1169	2026-06-13 17:12:53.340294-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
1170	2026-06-13 17:12:53.340294-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
1171	2026-06-13 17:12:59.168527-04	conexiones_activas	8.0000	\N	conexiones	INFO	{}
1172	2026-06-13 17:12:59.168527-04	deadlocks	0.0000	\N	eventos	INFO	{}
1173	2026-06-13 17:12:59.168527-04	ratio_cache_hit	99.7500	\N	%	INFO	{}
1174	2026-06-13 17:12:59.168527-04	logins_fallidos_1h	0.0000	\N	intentos	INFO	{}
1175	2026-06-13 17:12:59.168527-04	ips_bloqueadas_24h	0.0000	\N	ips	INFO	{}
\.


--
-- Data for Name: umbral_alertas; Type: TABLE DATA; Schema: mon; Owner: postgres
--

COPY mon.umbral_alertas (id_umbral, nombre_metrica, operador, valor_umbral, severidad, descripcion, activo) FROM stdin;
1	conexiones_activas	>=	80.0000	ALTA	Demasiadas conexiones activas. Revisar pool o ataques.	t
2	deadlocks	>	0.0000	ALTA	Deadlocks detectados en la base.	t
3	ratio_cache_hit	<	95.0000	MEDIA	Baja eficiencia de cache.	t
4	logins_fallidos_1h	>=	10.0000	CRITICA	Posible fuerza bruta o ataque de credenciales.	t
5	ips_bloqueadas_24h	>=	5.0000	ALTA	Múltiples IPs bloqueadas recientemente.	t
\.


--
-- Data for Name: backup_configuracion_automatica; Type: TABLE DATA; Schema: ops; Owner: postgres
--

COPY ops.backup_configuracion_automatica (id_configuracion, activo, frecuencia_horas, ultima_ejecucion, proxima_ejecucion, estado_ultima_ejecucion, ultimo_id_backup, ultimo_archivo, ultimo_mensaje, actualizado_por, updated_at) FROM stdin;
1	t	1	2026-06-13 16:38:24.61801-04	2026-06-13 17:51:37.301408-04	EN_PROCESO	84467ad8-4c2a-484f-98c2-aa8bc4059881	backups\\supermarket_db_backup_2026-06-13_20-38-23.sql	Backup en proceso desde backend NestJS.	SISTEMA_BACKUP_AUTO	2026-06-13 17:51:48.73468-04
\.


--
-- Data for Name: backup_ejecuciones; Type: TABLE DATA; Schema: ops; Owner: postgres
--

COPY ops.backup_ejecuciones (id_backup, id_politica, tipo, iniciado_en, finalizado_en, ubicacion, cifrado, comprimido, hash_sha256, tamano_bytes, estado, mensaje, ejecutado_por) FROM stdin;
a7ff660d-b8f8-4e43-bb99-516d87d7f4fa	1	COMPLETO	2026-06-13 16:37:11.054045-04	2026-06-13 16:37:12.68948-04	backups\\supermarket_db_backup_2026-06-13_20-37-11.sql	t	t	90089a0e381e2556fa09191b49ab01b7c7d2ad9153a8681fa361ab47233bcce6	959796	EXITOSO	Backup manual ejecutado correctamente desde NestJS.	postgres
84467ad8-4c2a-484f-98c2-aa8bc4059881	1	COMPLETO	2026-06-13 16:38:23.722465-04	2026-06-13 16:38:24.611083-04	backups\\supermarket_db_backup_2026-06-13_20-38-23.sql	t	t	965ebc509fb7c79840a168dd8264e4d8fafbfd2a39f3622cb966ee080d0bf88b	960599	EXITOSO	Backup manual ejecutado correctamente desde NestJS.	postgres
0de3f7b7-338a-45af-a818-6c2a9d3b4c19	1	COMPLETO	2026-06-13 17:51:48.747389-04	\N	backups\\supermarket_db_backup_2026-06-13_21-51-48.sql	t	t	\N	\N	EN_PROCESO	\N	postgres
\.


--
-- Data for Name: backup_politicas; Type: TABLE DATA; Schema: ops; Owner: postgres
--

COPY ops.backup_politicas (id_politica, nombre, tipo, frecuencia, hora_recomendada, retencion_dias, cifrado_obligatorio, compresion_obligatoria, activo, descripcion) FROM stdin;
1	Backup completo diario	COMPLETO	Diario	02:00:00	30	t	t	t	Copia completa cifrada y comprimida cada madrugada.
2	Backup incremental cada 6 horas	INCREMENTAL	Cada 6 horas	06:00:00	14	t	t	t	Copia incremental para reducir pérdida de datos.
3	Archivado WAL continuo	WAL	Continuo	\N	14	t	t	t	Permite recuperación punto en el tiempo.
4	Copia externa diaria	OFFSITE	Diario	03:00:00	60	t	t	t	Copia fuera del servidor principal.
5	Prueba de restauración semanal	PRUEBA_RESTAURACION	Semanal	04:00:00	90	t	t	t	Verifica que los backups realmente restauren.
\.


--
-- Data for Name: backup_verificaciones; Type: TABLE DATA; Schema: ops; Owner: postgres
--

COPY ops.backup_verificaciones (id_verificacion, id_backup, fecha, verificado_por, restauracion_exitosa, mensaje) FROM stdin;
\.


--
-- Data for Name: destinos_backup; Type: TABLE DATA; Schema: ops; Owner: postgres
--

COPY ops.destinos_backup (id_destino, nombre, tipo, ruta_referencia, cifrado_obligatorio, inmutable, activo, created_at) FROM stdin;
1	Backup local cifrado	LOCAL	/backups/supermarket	t	f	t	2026-06-11 11:51:06.85233-04
2	Copia externa inmutable	SERVIDOR_REMOTO	backup-secundario.interno:/vault/supermarket	t	t	t	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: estado_replicacion; Type: TABLE DATA; Schema: ops; Owner: postgres
--

COPY ops.estado_replicacion (id_estado, id_nodo, fecha, estado, lag_segundos, wal_lsn, observacion) FROM stdin;
\.


--
-- Data for Name: ha_nodos; Type: TABLE DATA; Schema: ops; Owner: postgres
--

COPY ops.ha_nodos (id_nodo, nombre, tipo, host_referencia, puerto, prioridad_failover, activo, descripcion, created_at) FROM stdin;
1	postgres-primary	PRIMARIO	postgres-primary.interno.local	5432	1	t	Servidor principal de producción.	2026-06-11 11:51:06.85233-04
2	postgres-replica-1	REPLICA	postgres-replica-1.interno.local	5432	2	t	Réplica de lectura y contingencia.	2026-06-11 11:51:06.85233-04
3	postgres-backup	BACKUP	postgres-backup.interno.local	5432	3	t	Servidor de backups y pruebas de restauración.	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: politicas_retencion_backup; Type: TABLE DATA; Schema: ops; Owner: postgres
--

COPY ops.politicas_retencion_backup (id_politica, nombre, tipo_backup, conservar_dias, minimo_copias, descripcion, activo) FROM stdin;
1	Diario completo	COMPLETO	30	7	Mantener al menos 7 copias completas recientes.	t
2	Incremental 6 horas	INCREMENTAL	14	20	Backups incrementales para reducir pérdida de datos.	t
3	Archivado WAL	WAL	30	1	Permite recuperación a punto exacto en el tiempo.	t
4	Prueba mensual	PRUEBA_RESTAURACION	180	1	Evidencia de que los backups restauran correctamente.	t
\.


--
-- Data for Name: pruebas_restauracion_empresarial; Type: TABLE DATA; Schema: ops; Owner: postgres
--

COPY ops.pruebas_restauracion_empresarial (id_prueba, id_backup, ambiente_destino, fecha_inicio, fecha_fin, exitoso, rpo_minutos, rto_minutos, verificacion_hash, observacion, probado_por) FROM stdin;
\.


--
-- Data for Name: anonimizaciones; Type: TABLE DATA; Schema: privacy; Owner: postgres
--

COPY privacy.anonimizaciones (id_anonimizacion, id_cliente, fecha, ejecutado_por, motivo, hash_cliente, observacion) FROM stdin;
\.


--
-- Data for Name: politicas_retencion_datos; Type: TABLE DATA; Schema: privacy; Owner: postgres
--

COPY privacy.politicas_retencion_datos (id_politica, esquema, tabla, tipo_dato, conservar_dias, accion, descripcion, activo) FROM stdin;
1	app	ventas	VENTAS_COMERCIALES	1825	CONSERVAR	Conservar ventas por 5 años para fines contables.	t
2	audit	eventos	AUDITORIA_SEGURIDAD	1825	CONSERVAR	Conservar auditoría de seguridad por 5 años.	t
3	audit	login_intentos	LOGINS	365	ARCHIVAR	Conservar intentos de login por 1 año.	t
4	app	clientes	DATOS_PERSONALES	1095	ANONIMIZAR	Anonimizar clientes inactivos luego de 3 años sin compras.	t
5	ai	alertas_seguridad	ALERTAS_IA	730	ARCHIVAR	Conservar alertas IA por 2 años.	t
\.


--
-- Data for Name: solicitudes_privacidad; Type: TABLE DATA; Schema: privacy; Owner: postgres
--

COPY privacy.solicitudes_privacidad (id_solicitud, id_cliente, tipo, estado, motivo, solicitado_por, fecha_solicitud, fecha_resolucion, resolucion) FROM stdin;
cb841acb-9797-4a61-9864-3f7224e400ad	\N	ACCESO	EN_REVISION	Solicitud de acceso a datos personales registrada desde backend	postgres	2026-06-11 21:34:08.763692-04	2026-06-11 21:37:51.169263-04	Solicitud marcada en revisión desde el panel empresarial.
30145e99-4c94-42de-8ce6-d866c475b24a	\N	ACCESO	EN_REVISION	Solicitud de acceso a datos personales registrada desde el panel empresarial.	postgres	2026-06-11 21:37:52.023923-04	2026-06-11 21:37:55.720349-04	Solicitud marcada en revisión desde el panel empresarial.
475da4a5-8ac8-457c-ad96-867d411ba9b4	\N	ACCESO	EN_REVISION	Solicitud de acceso a datos personales registrada desde el panel empresarial.	postgres	2026-06-11 21:38:01.398968-04	2026-06-11 21:38:02.36033-04	Solicitud marcada en revisión desde el panel empresarial.
c5e150ca-710f-4e2a-87ea-0be836075fd6	\N	ACCESO	PENDIENTE	Solicitud de prueba registrada desde CMD	postgres	2026-06-12 10:00:18.892449-04	\N	\N
\.


--
-- Data for Name: ejecuciones_pruebas; Type: TABLE DATA; Schema: qa; Owner: postgres
--

COPY qa.ejecuciones_pruebas (id_ejecucion, id_prueba, fecha, ejecutado_por, resultado, evidencia, observacion) FROM stdin;
cca27fcd-252e-4ef5-96e4-5d65e0831bcd	4	2026-06-11 21:49:24.75605-04	postgres	APROBADA	SELECT * FROM audit.verificar_integridad_cadena();	Cadena de auditoría verificada correctamente desde backend
57914339-437f-4d58-ba4d-bde7e8ceb123	4	2026-06-11 21:57:38.019381-04	postgres	APROBADA	SELECT * FROM audit.verificar_integridad_cadena();	Cadena de auditoría verificada correctamente desde el panel empresarial.
fcb9cb3b-b142-49bd-a2ce-d7483796ab64	6	2026-06-11 21:57:40.916678-04	postgres	APROBADA	Uso de consultas parametrizadas con $1, $2, $3 en pg.	Validación de protección contra SQL Injection desde el panel empresarial.
8eaf82b8-7e6b-4d4f-b703-cefdb8f60b67	4	2026-06-12 10:09:59.415918-04	postgres	APROBADA	Cadena de auditoria verificada desde CMD	Prueba registrada correctamente
\.


--
-- Data for Name: pruebas_seguridad; Type: TABLE DATA; Schema: qa; Owner: postgres
--

COPY qa.pruebas_seguridad (id_prueba, codigo, categoria, nombre, descripcion, resultado_esperado, criticidad, activo) FROM stdin;
1	QA-SEC-001	Autenticación	Bloqueo por intentos fallidos	Intentar contraseña incorrecta repetidas veces.	Usuario o IP bloqueado y evento registrado.	CRITICA	t
2	QA-SEC-002	Autorización	Aislamiento por sucursal	Usuario de una sucursal intenta ver datos de otra.	La política RLS impide el acceso.	CRITICA	t
3	QA-SEC-003	Horario	Acceso fuera de horario	Cajero intenta iniciar sesión fuera del horario permitido.	Acceso denegado y auditado.	ALTA	t
4	QA-SEC-004	Auditoría	Integridad de auditoría	Verificar cadena de hash de eventos.	La función de verificación retorna integridad correcta.	CRITICA	t
5	QA-SEC-005	Backups	Restauración comprobada	Restaurar backup en ambiente RESPALDO.	Restauración exitosa con RPO/RTO registrados.	CRITICA	t
6	QA-SEC-006	SQL Injection	Consultas parametrizadas	Probar entradas con caracteres maliciosos desde backend.	El backend no concatena SQL y no expone información.	CRITICA	t
7	QA-SEC-007	IA Seguridad	Detección de intrusión	Generar múltiples fallos de login desde una IP.	IA clasifica riesgo alto/crítico y activa defensa.	ALTA	t
8	QA-SEC-008	Privacidad	Anonimización controlada	Anonimizar cliente inactivo.	Datos sensibles se eliminan o reemplazan y queda evidencia.	ALTA	t
\.


--
-- Data for Name: reportes_generados; Type: TABLE DATA; Schema: rpt; Owner: postgres
--

COPY rpt.reportes_generados (id_reporte, fecha, tipo, formato, parametros, generado_por, usuario_app, rol_app, id_sucursal, confidencial, hash_reporte, observacion) FROM stdin;
3a029abc-8456-419b-a002-fd133e3e68b6	2026-06-11 20:05:07.718156-04	VENTAS_DIARIAS	PDF	{"desde": "2026-06-11", "hasta": "2026-06-11"}	\N	\N	ANONIMO	\N	t	de5ff26d65b554f0f6b0724ab030467a41a5352d8e71282ccca99eac00c3a0b1	\N
867bfe20-a2a9-440a-8799-dcf9cc71b2d6	2026-06-11 20:05:38.73647-04	VENTAS_DIARIAS	PDF	{"modulo": "rpt", "origen": "panel_empresarial", "fecha_generacion_ui": "2026-06-12T00:05:38.727Z"}	\N	\N	ANONIMO	\N	t	c440c49aea1178960e0668d748bcb144f45e37ba2700b7034890a08ec4f997d4	\N
998118ff-34b4-4369-92d4-2a4184bb9804	2026-06-11 20:05:41.168514-04	INVENTARIO_CRITICO	PDF	{"modulo": "rpt", "origen": "panel_empresarial", "fecha_generacion_ui": "2026-06-12T00:05:41.160Z"}	\N	\N	ANONIMO	\N	t	3356d19762eb50bb99104f55eff28c48bd7c02bb598c0d6976a023f343f7b4d0	\N
87ade0e3-2a1a-4fa4-ad96-7fcf6c4ff07a	2026-06-12 09:48:38.423157-04	VENTAS_DIARIAS	PDF	{"origen": "CMD"}	\N	\N	ANONIMO	\N	t	cd943144326a89090a928bf83c42f92195a76134724d819cbffd166337f4f299	\N
d81bbf97-14a9-48ad-8337-447129db993a	2026-06-12 11:13:14.885733-04	VENTAS_DIARIAS	PDF	{"desde": "2026-06-11", "hasta": "2026-06-12"}	\N	\N	ANONIMO	\N	t	e678178f4b2606d5c9d677076f9f72bb2615272dfa052a7c0922535d58756636	\N
\.


--
-- Data for Name: configuracion_seguridad; Type: TABLE DATA; Schema: sec; Owner: postgres
--

COPY sec.configuracion_seguridad (clave, valor, descripcion, updated_at, requiere_tls, entorno) FROM stdin;
firewall_logico_activo	true	Activa validación de IP permitida/bloqueada desde SQL.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
bloqueo_ip_automatico	true	Permite que la IA bloquee IPs sospechosas temporalmente.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
riesgo_login_bloqueo_ip	85	Puntaje desde el cual se bloquea la IP.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
riesgo_login_2fa	55	Puntaje desde el cual se exige doble factor.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
riesgo_login_alerta	65	Puntaje desde el cual se genera alerta de seguridad.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
max_intentos_login	5	Intentos fallidos antes de bloqueo del usuario.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
minutos_bloqueo_usuario	15	Tiempo de bloqueo temporal de cuenta.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
minutos_bloqueo_ip	30	Tiempo de bloqueo automático de IP sospechosa.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
timezone_negocio	America/La_Paz	Zona horaria usada para horarios de acceso.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
tls_obligatorio	false	En producción debe ser true. La validación real se refuerza con pg_hba.conf y postgresql.conf.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
solo_backend_conecta_bd	true	La base no debe exponerse al público; solo backend/VPN/IPs autorizadas.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
sql_injection_backend_parametrizado	true	El backend debe usar consultas parametrizadas.	2026-06-11 11:51:06.85233-04	f	DESARROLLO
\.


--
-- Data for Name: horarios_acceso; Type: TABLE DATA; Schema: sec; Owner: postgres
--

COPY sec.horarios_acceso (id_horario, rol, dia_semana, hora_inicio, hora_fin, permitido, descripcion) FROM stdin;
1	ADMIN	0	00:00:00	23:59:00	t	Administración con 2FA y auditoría reforzada
2	ADMIN	1	00:00:00	23:59:00	t	Administración con 2FA y auditoría reforzada
3	ADMIN	2	00:00:00	23:59:00	t	Administración con 2FA y auditoría reforzada
4	ADMIN	3	00:00:00	23:59:00	t	Administración con 2FA y auditoría reforzada
5	ADMIN	4	00:00:00	23:59:00	t	Administración con 2FA y auditoría reforzada
6	ADMIN	5	00:00:00	23:59:00	t	Administración con 2FA y auditoría reforzada
7	ADMIN	6	00:00:00	23:59:00	t	Administración con 2FA y auditoría reforzada
8	GERENTE_GENERAL	0	06:00:00	23:00:00	t	Horario gerencial ampliado
9	GERENTE_GENERAL	1	06:00:00	23:00:00	t	Horario gerencial ampliado
10	GERENTE_GENERAL	2	06:00:00	23:00:00	t	Horario gerencial ampliado
11	GERENTE_GENERAL	3	06:00:00	23:00:00	t	Horario gerencial ampliado
12	GERENTE_GENERAL	4	06:00:00	23:00:00	t	Horario gerencial ampliado
13	GERENTE_GENERAL	5	06:00:00	23:00:00	t	Horario gerencial ampliado
14	GERENTE_GENERAL	6	06:00:00	23:00:00	t	Horario gerencial ampliado
15	CAJERO	0	06:00:00	22:30:00	t	Horario operativo de cajas
16	CAJERO	1	06:00:00	22:30:00	t	Horario operativo de cajas
17	CAJERO	2	06:00:00	22:30:00	t	Horario operativo de cajas
18	CAJERO	3	06:00:00	22:30:00	t	Horario operativo de cajas
19	CAJERO	4	06:00:00	22:30:00	t	Horario operativo de cajas
20	CAJERO	5	06:00:00	22:30:00	t	Horario operativo de cajas
21	CAJERO	6	06:00:00	22:30:00	t	Horario operativo de cajas
22	ALMACENERO	0	06:00:00	21:00:00	t	Horario operativo de almacén
23	ALMACENERO	1	06:00:00	21:00:00	t	Horario operativo de almacén
24	ALMACENERO	2	06:00:00	21:00:00	t	Horario operativo de almacén
25	ALMACENERO	3	06:00:00	21:00:00	t	Horario operativo de almacén
26	ALMACENERO	4	06:00:00	21:00:00	t	Horario operativo de almacén
27	ALMACENERO	5	06:00:00	21:00:00	t	Horario operativo de almacén
28	ALMACENERO	6	06:00:00	21:00:00	t	Horario operativo de almacén
29	AUDITOR	1	07:00:00	19:00:00	t	Horario administrativo de auditoría
30	AUDITOR	2	07:00:00	19:00:00	t	Horario administrativo de auditoría
31	AUDITOR	3	07:00:00	19:00:00	t	Horario administrativo de auditoría
32	AUDITOR	4	07:00:00	19:00:00	t	Horario administrativo de auditoría
33	AUDITOR	5	07:00:00	19:00:00	t	Horario administrativo de auditoría
34	SISTEMA_IA	0	00:00:00	23:59:00	t	Procesos automáticos de IA
35	SISTEMA_IA	1	00:00:00	23:59:00	t	Procesos automáticos de IA
36	SISTEMA_IA	2	00:00:00	23:59:00	t	Procesos automáticos de IA
37	SISTEMA_IA	3	00:00:00	23:59:00	t	Procesos automáticos de IA
38	SISTEMA_IA	4	00:00:00	23:59:00	t	Procesos automáticos de IA
39	SISTEMA_IA	5	00:00:00	23:59:00	t	Procesos automáticos de IA
40	SISTEMA_IA	6	00:00:00	23:59:00	t	Procesos automáticos de IA
\.


--
-- Data for Name: ip_bloqueadas; Type: TABLE DATA; Schema: sec; Owner: postgres
--

COPY sec.ip_bloqueadas (id_bloqueo, ip, motivo, bloqueada_desde, bloqueada_hasta, severidad, creada_por_ia, activa) FROM stdin;
1	127.0.0.1	IP no permitida o bloqueada	2026-06-11 11:51:42.115306-04	2026-06-11 12:21:42.115306-04	CRITICA	t	f
\.


--
-- Data for Name: ip_permitidas; Type: TABLE DATA; Schema: sec; Owner: postgres
--

COPY sec.ip_permitidas (id_ip, red, descripcion, rol, id_sucursal, activa, created_at) FROM stdin;
1	127.0.0.1/32	Servidor local	\N	\N	t	2026-06-11 11:51:06.85233-04
2	::1/128	Servidor local IPv6	\N	\N	t	2026-06-11 11:51:06.85233-04
3	10.0.0.0/8	Red privada empresarial	\N	\N	t	2026-06-11 11:51:06.85233-04
4	172.16.0.0/12	Red privada empresarial	\N	\N	t	2026-06-11 11:51:06.85233-04
5	192.168.0.0/16	Red privada empresarial	\N	\N	t	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: password_historial; Type: TABLE DATA; Schema: sec; Owner: postgres
--

COPY sec.password_historial (id_historial, id_usuario, password_hash, creado_en) FROM stdin;
\.


--
-- Data for Name: politica_password; Type: TABLE DATA; Schema: sec; Owner: postgres
--

COPY sec.politica_password (id_politica, min_longitud, exigir_mayuscula, exigir_minuscula, exigir_numero, exigir_simbolo, max_dias_vigencia, historial_no_repetir, updated_at) FROM stdin;
1	12	t	t	t	t	90	5	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: rotaciones_secretos; Type: TABLE DATA; Schema: sec; Owner: postgres
--

COPY sec.rotaciones_secretos (id_rotacion, id_secreto, fecha, ejecutado_por, motivo, resultado, observacion) FROM stdin;
\.


--
-- Data for Name: secretos_referenciados; Type: TABLE DATA; Schema: sec; Owner: postgres
--

COPY sec.secretos_referenciados (id_secreto, nombre, proveedor, ruta_referencia, descripcion, rotacion_dias, ultima_rotacion, proxima_rotacion, activo, created_at) FROM stdin;
f0c1f131-a053-4df3-b33e-c1e9fd48078a	APP_CRYPTO_KEY	ENV	SUPERMARKET_APP_CRYPTO_KEY	Clave usada por pgcrypto. No guardar valor en SQL.	60	2026-06-11 11:51:06.85233-04	2026-08-10 11:51:06.85233-04	t	2026-06-11 11:51:06.85233-04
51c34ae0-86a7-4188-9fe7-ee385768a553	DB_PASSWORD_BACKEND	ENV	SUPERMARKET_DB_PASSWORD	Contraseña del usuario técnico del backend.	90	2026-06-11 11:51:06.85233-04	2026-09-09 11:51:06.85233-04	t	2026-06-11 11:51:06.85233-04
\.


--
-- Data for Name: sesiones_activas; Type: TABLE DATA; Schema: sec; Owner: postgres
--

COPY sec.sesiones_activas (id_sesion, id_usuario, username, rol, id_sucursal, ip, user_agent, inicio_en, ultimo_uso_en, finalizada_en, estado) FROM stdin;
ad7d0b3b-657c-4e5b-9596-c7fc29ae2be3	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	pgAdmin	2026-06-11 11:56:37.556151-04	2026-06-11 11:56:37.556151-04	\N	ACTIVA
6c0b101c-0cb2-4d55-9e54-85298bd6dc31	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Backend Test	2026-06-11 12:41:39.433925-04	2026-06-11 12:41:39.433925-04	\N	ACTIVA
c3e03b0a-3290-46e8-ad3f-eab7b22b7449	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:02:40.147486-04	2026-06-11 18:02:40.147486-04	\N	ACTIVA
1b9dd571-eabd-4218-8c62-2bc64f7f4ac3	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:03:01.276049-04	2026-06-11 18:03:01.276049-04	\N	ACTIVA
81443a90-5751-47cf-b23b-41aed7352191	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:23:21.075883-04	2026-06-11 18:23:21.075883-04	\N	ACTIVA
bde5a293-3964-4943-aede-343f9259ece3	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:36:10.286472-04	2026-06-11 18:36:10.286472-04	\N	ACTIVA
8aabd30b-6200-4ba8-b6f9-bb1db413d915	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:36:36.750169-04	2026-06-11 18:36:36.750169-04	\N	ACTIVA
f2305bc2-9518-4ced-8fb8-4c1c5f923763	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 18:36:38.602283-04	2026-06-11 18:36:38.602283-04	\N	ACTIVA
c12506d9-f84a-4c8a-aa36-18df780ac493	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:14:23.349919-04	2026-06-11 19:14:23.349919-04	\N	ACTIVA
ed22bc24-b53d-4815-bd11-816dcef76ec2	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:21:57.627451-04	2026-06-11 19:21:57.627451-04	\N	ACTIVA
7d3507c1-4e63-4199-91fb-efa46dd32b76	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:24:49.495312-04	2026-06-11 19:24:49.495312-04	\N	ACTIVA
7b58b39a-c67a-4b85-a4f8-2c87dae4ef49	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:24:53.334347-04	2026-06-11 19:24:53.334347-04	\N	ACTIVA
078ad697-4eed-466f-8a92-824cac37bfa4	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:26:33.40348-04	2026-06-11 19:26:33.40348-04	\N	ACTIVA
b4395fda-f4ef-4059-bb04-0da21c4ee57f	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:26:35.190435-04	2026-06-11 19:26:35.190435-04	\N	ACTIVA
39ef9108-d062-4fba-812d-84c1c756dff1	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 19:33:10.115032-04	2026-06-11 19:33:10.115032-04	\N	ACTIVA
95a8eb89-0ad1-4d8b-929f-8b9e7879209c	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 21:05:54.459467-04	2026-06-11 21:05:54.459467-04	\N	ACTIVA
0a44c9b5-131d-4c25-971a-e62ca23d9ee3	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 22:32:17.457506-04	2026-06-11 22:32:17.457506-04	\N	ACTIVA
f0446b28-0cc4-47b8-86e6-a2a965d78946	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-11 23:26:45.051914-04	2026-06-11 23:26:45.051914-04	\N	ACTIVA
589495c8-5767-4935-b620-8dbd07b104d1	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 08:40:57.947466-04	2026-06-12 08:40:57.947466-04	\N	ACTIVA
2b5619db-ff61-4c7a-a3af-4ef9be887d0d	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 08:41:03.25697-04	2026-06-12 08:41:03.25697-04	\N	ACTIVA
b92e5bfc-58dc-4215-932b-4211140f42dc	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Backend Test	2026-06-12 10:55:33.85142-04	2026-06-12 10:55:33.85142-04	\N	ACTIVA
1eaa172e-e7e5-4828-a1cd-2e3884391076	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Backend Test	2026-06-12 10:59:41.212714-04	2026-06-12 10:59:41.212714-04	\N	ACTIVA
8f22e4eb-1bd3-4f59-8963-b85549a87f6d	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 12:07:18.11714-04	2026-06-12 12:07:18.11714-04	\N	ACTIVA
1658308d-f3a2-4278-a882-19d017e221b4	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 15:22:37.94519-04	2026-06-12 15:22:37.94519-04	\N	ACTIVA
2643f654-223a-4de5-a213-9cab10d4cf65	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:25:15.888115-04	2026-06-12 16:25:15.888115-04	\N	ACTIVA
18215e11-7a78-48c2-9940-ad3c850dc91f	220bcdac-89f8-4e8b-b911-75f9bbabe9ff	gerente	GERENTE_GENERAL	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:26:00.661065-04	2026-06-12 16:26:00.661065-04	\N	ACTIVA
85119ccf-393e-4034-8efa-e28f6c78494e	8288ec0e-3c6d-43ba-8bee-765a8419883e	auditor	AUDITOR	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:26:26.814317-04	2026-06-12 16:26:26.814317-04	\N	ACTIVA
42bc8428-d0ba-4f4d-9ac2-543067ceeba8	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:27:04.674925-04	2026-06-12 16:27:04.674925-04	\N	ACTIVA
c0578a38-2903-44c2-ab2d-669df97a68af	8bb51c66-7b65-4b6e-8412-e548133f3e4a	cajero_sur	CAJERO	2	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:27:38.061378-04	2026-06-12 16:27:38.061378-04	\N	ACTIVA
35aacae6-c5d9-447e-93cc-723d07243e60	9f5f2051-1a46-4431-99aa-c3b44ec53811	cajero_elalto	CAJERO	3	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:28:00.632724-04	2026-06-12 16:28:00.632724-04	\N	ACTIVA
e80c3b97-ea2c-4582-abe6-ab30f43f51ae	9a733efa-12a0-4f43-a560-aebf811dc11a	almacen_centro	ALMACENERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:28:20.609303-04	2026-06-12 16:28:20.609303-04	\N	ACTIVA
0ef60425-a63e-4c04-942b-aac35620950d	19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	ia_bot	SISTEMA_IA	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:28:47.167669-04	2026-06-12 16:28:47.167669-04	\N	ACTIVA
4b43e367-1733-408b-ac67-bb81b5a8e9e9	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Backend Test	2026-06-12 16:29:37.980496-04	2026-06-12 16:29:37.980496-04	\N	ACTIVA
e8a9a649-0f34-4f55-9f33-d2dc4a37fff6	8bb51c66-7b65-4b6e-8412-e548133f3e4a	cajero_sur	CAJERO	2	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:31:13.34817-04	2026-06-12 16:31:13.34817-04	\N	ACTIVA
8bb9744b-d610-411a-ab72-db44aecb3627	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 16:48:03.546385-04	2026-06-12 16:48:03.546385-04	\N	ACTIVA
ee6533b6-0ece-45fc-bcb8-78897f24d433	8bb51c66-7b65-4b6e-8412-e548133f3e4a	cajero_sur	CAJERO	2	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 18:52:52.076786-04	2026-06-12 18:52:52.076786-04	\N	ACTIVA
c4cab920-780e-46a9-bf8c-08dde8a2bd7a	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 19:11:53.715041-04	2026-06-12 19:11:53.715041-04	\N	ACTIVA
b9ac9e0d-88a5-4485-af89-c2483f82d53d	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 19:12:42.154824-04	2026-06-12 19:12:42.154824-04	\N	ACTIVA
e9d59e53-43cd-4fe1-b13a-6d32dcec8454	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 19:57:17.064097-04	2026-06-12 19:57:17.064097-04	\N	ACTIVA
b57b6000-e0d2-4eae-90eb-cc2105562a49	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 20:01:20.523386-04	2026-06-12 20:01:20.523386-04	\N	ACTIVA
d1c483bf-1326-4ea5-804a-52154efe2054	8bb51c66-7b65-4b6e-8412-e548133f3e4a	cajero_sur	CAJERO	2	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 20:02:08.423585-04	2026-06-12 20:02:08.423585-04	\N	ACTIVA
d08f0bd6-8067-440d-b28d-98501c11ab9c	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 20:03:19.935207-04	2026-06-12 20:03:19.935207-04	\N	ACTIVA
2070d504-0e1b-4599-bf56-c91be0851f84	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 20:03:22.616541-04	2026-06-12 20:03:22.616541-04	\N	ACTIVA
9e014a59-6821-46bf-bef1-5a55ba894842	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Backend Test	2026-06-12 21:13:13.212924-04	2026-06-12 21:13:13.212924-04	\N	ACTIVA
e89246d6-d62f-48c3-8969-45b7d934170f	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 21:37:17.173862-04	2026-06-12 21:37:17.173862-04	\N	ACTIVA
416e7789-e384-4283-adc4-3fa9ae36da80	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 22:32:22.305219-04	2026-06-12 22:32:22.305219-04	\N	ACTIVA
1607048c-4e08-4986-8ac0-ba28c6d98942	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 22:38:56.912385-04	2026-06-12 22:38:56.912385-04	\N	ACTIVA
70e18228-1b55-4464-bff5-33292a102d55	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 22:51:51.293096-04	2026-06-12 22:51:51.293096-04	\N	ACTIVA
ceb447de-b248-4c3c-a7b2-37e1cce8e045	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:12:40.676241-04	2026-06-12 23:12:40.676241-04	\N	ACTIVA
74ec4dd4-be8c-4019-a8b6-d9f49bf7cc9d	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:16:02.155609-04	2026-06-12 23:16:02.155609-04	\N	ACTIVA
9b8dc022-d9f2-4ecd-9a8d-6d34206452b0	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:22:15.81431-04	2026-06-12 23:22:15.81431-04	\N	ACTIVA
ad0a5c0e-7e6a-4821-b7b5-de2bccaa2f7e	19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	ia_bot	SISTEMA_IA	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:26:34.079059-04	2026-06-12 23:26:34.079059-04	\N	ACTIVA
0714474a-e10e-4594-855d-415268a864d7	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:27:00.883263-04	2026-06-12 23:27:00.883263-04	\N	ACTIVA
2b392113-f189-4f5f-b139-9752c91ebec8	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:42:06.268587-04	2026-06-12 23:42:06.268587-04	\N	ACTIVA
fd35e3be-791e-4a7d-94aa-615fd5198ded	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:50:45.911685-04	2026-06-12 23:50:45.911685-04	\N	ACTIVA
2f568b8e-d7be-44f0-a6c0-f6b2e4b2ca41	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-12 23:58:22.261605-04	2026-06-12 23:58:22.261605-04	\N	ACTIVA
89d10b30-1aa0-4f00-9d06-132cacbecaee	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 09:28:31.067738-04	2026-06-13 09:28:31.067738-04	\N	ACTIVA
b47ec8b5-0410-41c4-9e56-6cae88b424b7	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 09:44:17.895709-04	2026-06-13 09:44:17.895709-04	\N	ACTIVA
01cd8c9e-4851-486d-8e0e-36663c8f2f60	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 10:10:06.03852-04	2026-06-13 10:10:06.03852-04	\N	ACTIVA
c326ae1a-6752-4c11-b4b6-87dab941e757	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Backend Test	2026-06-13 11:54:59.77671-04	2026-06-13 11:54:59.77671-04	\N	ACTIVA
2e872c96-6b3b-43d1-8492-34775e4077a5	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Backend Test	2026-06-13 11:55:07.964894-04	2026-06-13 11:55:07.964894-04	\N	ACTIVA
c409ac49-c069-4dfd-bfe4-083c7a9c88ca	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 14:50:46.418334-04	2026-06-13 14:50:46.418334-04	\N	ACTIVA
bc8f626a-9fe8-422d-85c8-701d404e0eb1	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:02:44.95931-04	2026-06-13 15:02:44.95931-04	\N	ACTIVA
1bcac037-94c9-44d3-8fe9-f957eaaef8cb	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:03:27.018944-04	2026-06-13 15:03:27.018944-04	\N	ACTIVA
0aded8c3-9cc8-47f7-b54d-b2748f625acd	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:51:36.028166-04	2026-06-13 15:51:36.028166-04	\N	ACTIVA
467abd29-5dea-4348-892f-dc2bfbf0b897	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:53:27.911597-04	2026-06-13 15:53:27.911597-04	\N	ACTIVA
7cebe6be-eeaa-4927-9b8a-efb8376cbac8	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:54:16.824987-04	2026-06-13 15:54:16.824987-04	\N	ACTIVA
59f882f8-e812-4c00-a4d1-b75f130f0249	8bb51c66-7b65-4b6e-8412-e548133f3e4a	cajero_sur	CAJERO	2	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:56:23.411431-04	2026-06-13 15:56:23.411431-04	\N	ACTIVA
265b4077-59dd-44a9-882f-4f9997100b22	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 15:58:27.366254-04	2026-06-13 15:58:27.366254-04	\N	ACTIVA
c0e82322-505a-4c3d-9ab5-906289d2b117	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:07:31.639383-04	2026-06-13 16:07:31.639383-04	\N	ACTIVA
aba3f8ca-4987-433b-ad85-5a67463200b5	e22d9ff3-6c66-4800-bbc1-d510cd79cc68	cajero_centro	CAJERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:08:35.908512-04	2026-06-13 16:08:35.908512-04	\N	ACTIVA
839265dd-a96d-456e-b892-bc11562ff83a	220bcdac-89f8-4e8b-b911-75f9bbabe9ff	gerente	GERENTE_GENERAL	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:10:36.539962-04	2026-06-13 16:10:36.539962-04	\N	ACTIVA
c72f3ae8-3b21-4190-8f2b-17e955843601	9f5f2051-1a46-4431-99aa-c3b44ec53811	cajero_elalto	CAJERO	3	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:12:14.838926-04	2026-06-13 16:12:14.838926-04	\N	ACTIVA
5bb25516-0806-46b0-958a-1bf163a10906	9a733efa-12a0-4f43-a560-aebf811dc11a	almacen_centro	ALMACENERO	1	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:12:38.479319-04	2026-06-13 16:12:38.479319-04	\N	ACTIVA
22143436-4464-457e-82c8-f35247e8c3d2	19bc5da3-4864-4ddf-ab7d-1f6a2e8c05d9	ia_bot	SISTEMA_IA	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:13:04.862445-04	2026-06-13 16:13:04.862445-04	\N	ACTIVA
0221d61d-93f1-4262-a1bc-90e1f1b60123	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 16:13:37.298252-04	2026-06-13 16:13:37.298252-04	\N	ACTIVA
93eb73aa-c50b-4e7f-8b46-2302732caff5	d59131e8-889f-4620-a173-69299bf7ce0e	admin	ADMIN	\N	127.0.0.1	Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36 Edg/149.0.0.0	2026-06-13 17:02:42.214008-04	2026-06-13 17:02:42.214008-04	\N	ACTIVA
\.


--
-- Data for Name: usuario_mfa; Type: TABLE DATA; Schema: sec; Owner: postgres
--

COPY sec.usuario_mfa (id_mfa, id_usuario, metodo, activo, secreto_enc, codigo_hash, codigo_expira_en, ultimo_uso_en, created_at) FROM stdin;
1	d59131e8-889f-4620-a173-69299bf7ce0e	TOTP_DEMO	t	\N	$2a$12$mDBOCdae107vd4ni3mS8ouQ2SrG5bgCtoGtrQd4pKPZhEY.JZHCxa	2027-06-11 11:51:06.85233-04	2026-06-13 17:02:42.214008-04	2026-06-11 11:51:06.85233-04
3	8288ec0e-3c6d-43ba-8bee-765a8419883e	TOTP_DEMO	t	\N	$2a$12$w.9HWqd5untSbGOjIRuvr.wQV8EKUCFHh6Y27xgyt4oK0OK1v991a	2027-06-11 11:51:06.85233-04	2026-06-12 16:26:26.814317-04	2026-06-11 11:51:06.85233-04
2	220bcdac-89f8-4e8b-b911-75f9bbabe9ff	TOTP_DEMO	t	\N	$2a$12$p.qMCmmsz0sIxHJdmxlDfefzLvvXLI/CUjQjUkKr8X939M0vVbKJK	2027-06-11 11:51:06.85233-04	2026-06-13 16:10:36.539962-04	2026-06-11 11:51:06.85233-04
\.


--
-- Name: alertas_negocio_id_alerta_seq; Type: SEQUENCE SET; Schema: ai; Owner: postgres
--

SELECT pg_catalog.setval('ai.alertas_negocio_id_alerta_seq', 1, false);


--
-- Name: alertas_seguridad_id_alerta_seq; Type: SEQUENCE SET; Schema: ai; Owner: postgres
--

SELECT pg_catalog.setval('ai.alertas_seguridad_id_alerta_seq', 22, true);


--
-- Name: prediccion_demanda_id_prediccion_seq; Type: SEQUENCE SET; Schema: ai; Owner: postgres
--

SELECT pg_catalog.setval('ai.prediccion_demanda_id_prediccion_seq', 1, false);


--
-- Name: predicciones_externas_id_prediccion_seq; Type: SEQUENCE SET; Schema: ai; Owner: postgres
--

SELECT pg_catalog.setval('ai.predicciones_externas_id_prediccion_seq', 1, false);


--
-- Name: riesgos_acceso_id_riesgo_seq; Type: SEQUENCE SET; Schema: ai; Owner: postgres
--

SELECT pg_catalog.setval('ai.riesgos_acceso_id_riesgo_seq', 89, true);


--
-- Name: riesgos_venta_id_riesgo_seq; Type: SEQUENCE SET; Schema: ai; Owner: postgres
--

SELECT pg_catalog.setval('ai.riesgos_venta_id_riesgo_seq', 1, false);


--
-- Name: cajas_id_caja_seq; Type: SEQUENCE SET; Schema: app; Owner: postgres
--

SELECT pg_catalog.setval('app.cajas_id_caja_seq', 6, true);


--
-- Name: categorias_id_categoria_seq; Type: SEQUENCE SET; Schema: app; Owner: postgres
--

SELECT pg_catalog.setval('app.categorias_id_categoria_seq', 7, true);


--
-- Name: movimientos_inventario_id_movimiento_seq; Type: SEQUENCE SET; Schema: app; Owner: postgres
--

SELECT pg_catalog.setval('app.movimientos_inventario_id_movimiento_seq', 120, true);


--
-- Name: productos_id_producto_seq; Type: SEQUENCE SET; Schema: app; Owner: postgres
--

SELECT pg_catalog.setval('app.productos_id_producto_seq', 20, true);


--
-- Name: proveedores_id_proveedor_seq; Type: SEQUENCE SET; Schema: app; Owner: postgres
--

SELECT pg_catalog.setval('app.proveedores_id_proveedor_seq', 4, true);


--
-- Name: roles_id_rol_seq; Type: SEQUENCE SET; Schema: app; Owner: postgres
--

SELECT pg_catalog.setval('app.roles_id_rol_seq', 6, true);


--
-- Name: sucursales_id_sucursal_seq; Type: SEQUENCE SET; Schema: app; Owner: postgres
--

SELECT pg_catalog.setval('app.sucursales_id_sucursal_seq', 3, true);


--
-- Name: venta_detalle_id_detalle_seq; Type: SEQUENCE SET; Schema: app; Owner: postgres
--

SELECT pg_catalog.setval('app.venta_detalle_id_detalle_seq', 120, true);


--
-- Name: eventos_id_evento_seq; Type: SEQUENCE SET; Schema: audit; Owner: postgres
--

SELECT pg_catalog.setval('audit.eventos_id_evento_seq', 627, true);


--
-- Name: login_intentos_id_login_seq; Type: SEQUENCE SET; Schema: audit; Owner: postgres
--

SELECT pg_catalog.setval('audit.login_intentos_id_login_seq', 89, true);


--
-- Name: ambientes_id_ambiente_seq; Type: SEQUENCE SET; Schema: gov; Owner: postgres
--

SELECT pg_catalog.setval('gov.ambientes_id_ambiente_seq', 5, true);


--
-- Name: controles_seguridad_id_control_seq; Type: SEQUENCE SET; Schema: gov; Owner: postgres
--

SELECT pg_catalog.setval('gov.controles_seguridad_id_control_seq', 9, true);


--
-- Name: versiones_base_datos_id_version_seq; Type: SEQUENCE SET; Schema: gov; Owner: postgres
--

SELECT pg_catalog.setval('gov.versiones_base_datos_id_version_seq', 3, true);


--
-- Name: fuentes_externas_id_fuente_seq; Type: SEQUENCE SET; Schema: integ; Owner: postgres
--

SELECT pg_catalog.setval('integ.fuentes_externas_id_fuente_seq', 3, true);


--
-- Name: sincronizaciones_id_sinc_seq; Type: SEQUENCE SET; Schema: integ; Owner: postgres
--

SELECT pg_catalog.setval('integ.sincronizaciones_id_sinc_seq', 3, true);


--
-- Name: metricas_sistema_id_metrica_seq; Type: SEQUENCE SET; Schema: mon; Owner: postgres
--

SELECT pg_catalog.setval('mon.metricas_sistema_id_metrica_seq', 1175, true);


--
-- Name: umbral_alertas_id_umbral_seq; Type: SEQUENCE SET; Schema: mon; Owner: postgres
--

SELECT pg_catalog.setval('mon.umbral_alertas_id_umbral_seq', 5, true);


--
-- Name: backup_politicas_id_politica_seq; Type: SEQUENCE SET; Schema: ops; Owner: postgres
--

SELECT pg_catalog.setval('ops.backup_politicas_id_politica_seq', 5, true);


--
-- Name: backup_verificaciones_id_verificacion_seq; Type: SEQUENCE SET; Schema: ops; Owner: postgres
--

SELECT pg_catalog.setval('ops.backup_verificaciones_id_verificacion_seq', 1, false);


--
-- Name: destinos_backup_id_destino_seq; Type: SEQUENCE SET; Schema: ops; Owner: postgres
--

SELECT pg_catalog.setval('ops.destinos_backup_id_destino_seq', 2, true);


--
-- Name: estado_replicacion_id_estado_seq; Type: SEQUENCE SET; Schema: ops; Owner: postgres
--

SELECT pg_catalog.setval('ops.estado_replicacion_id_estado_seq', 1, false);


--
-- Name: ha_nodos_id_nodo_seq; Type: SEQUENCE SET; Schema: ops; Owner: postgres
--

SELECT pg_catalog.setval('ops.ha_nodos_id_nodo_seq', 3, true);


--
-- Name: politicas_retencion_backup_id_politica_seq; Type: SEQUENCE SET; Schema: ops; Owner: postgres
--

SELECT pg_catalog.setval('ops.politicas_retencion_backup_id_politica_seq', 4, true);


--
-- Name: politicas_retencion_datos_id_politica_seq; Type: SEQUENCE SET; Schema: privacy; Owner: postgres
--

SELECT pg_catalog.setval('privacy.politicas_retencion_datos_id_politica_seq', 5, true);


--
-- Name: pruebas_seguridad_id_prueba_seq; Type: SEQUENCE SET; Schema: qa; Owner: postgres
--

SELECT pg_catalog.setval('qa.pruebas_seguridad_id_prueba_seq', 8, true);


--
-- Name: horarios_acceso_id_horario_seq; Type: SEQUENCE SET; Schema: sec; Owner: postgres
--

SELECT pg_catalog.setval('sec.horarios_acceso_id_horario_seq', 40, true);


--
-- Name: ip_bloqueadas_id_bloqueo_seq; Type: SEQUENCE SET; Schema: sec; Owner: postgres
--

SELECT pg_catalog.setval('sec.ip_bloqueadas_id_bloqueo_seq', 1, true);


--
-- Name: ip_permitidas_id_ip_seq; Type: SEQUENCE SET; Schema: sec; Owner: postgres
--

SELECT pg_catalog.setval('sec.ip_permitidas_id_ip_seq', 5, true);


--
-- Name: password_historial_id_historial_seq; Type: SEQUENCE SET; Schema: sec; Owner: postgres
--

SELECT pg_catalog.setval('sec.password_historial_id_historial_seq', 1, false);


--
-- Name: rotaciones_secretos_id_rotacion_seq; Type: SEQUENCE SET; Schema: sec; Owner: postgres
--

SELECT pg_catalog.setval('sec.rotaciones_secretos_id_rotacion_seq', 1, false);


--
-- Name: usuario_mfa_id_mfa_seq; Type: SEQUENCE SET; Schema: sec; Owner: postgres
--

SELECT pg_catalog.setval('sec.usuario_mfa_id_mfa_seq', 3, true);


--
-- Name: alertas_negocio alertas_negocio_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.alertas_negocio
    ADD CONSTRAINT alertas_negocio_pkey PRIMARY KEY (id_alerta);


--
-- Name: alertas_seguridad alertas_seguridad_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.alertas_seguridad
    ADD CONSTRAINT alertas_seguridad_pkey PRIMARY KEY (id_alerta);


--
-- Name: entrenamientos_modelo entrenamientos_modelo_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.entrenamientos_modelo
    ADD CONSTRAINT entrenamientos_modelo_pkey PRIMARY KEY (id_entrenamiento);


--
-- Name: features_venta features_venta_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.features_venta
    ADD CONSTRAINT features_venta_pkey PRIMARY KEY (id_venta);


--
-- Name: feedback_predicciones feedback_predicciones_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.feedback_predicciones
    ADD CONSTRAINT feedback_predicciones_pkey PRIMARY KEY (id_feedback);


--
-- Name: modelos_ia modelos_ia_nombre_key; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.modelos_ia
    ADD CONSTRAINT modelos_ia_nombre_key UNIQUE (nombre);


--
-- Name: modelos_ia modelos_ia_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.modelos_ia
    ADD CONSTRAINT modelos_ia_pkey PRIMARY KEY (id_modelo);


--
-- Name: prediccion_demanda prediccion_demanda_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.prediccion_demanda
    ADD CONSTRAINT prediccion_demanda_pkey PRIMARY KEY (id_prediccion);


--
-- Name: predicciones_externas predicciones_externas_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.predicciones_externas
    ADD CONSTRAINT predicciones_externas_pkey PRIMARY KEY (id_prediccion);


--
-- Name: predicciones_modelo predicciones_modelo_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.predicciones_modelo
    ADD CONSTRAINT predicciones_modelo_pkey PRIMARY KEY (id_prediccion);


--
-- Name: resultados_modelo_externo resultados_modelo_externo_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.resultados_modelo_externo
    ADD CONSTRAINT resultados_modelo_externo_pkey PRIMARY KEY (id_resultado);


--
-- Name: riesgos_acceso riesgos_acceso_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.riesgos_acceso
    ADD CONSTRAINT riesgos_acceso_pkey PRIMARY KEY (id_riesgo);


--
-- Name: riesgos_venta riesgos_venta_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.riesgos_venta
    ADD CONSTRAINT riesgos_venta_pkey PRIMARY KEY (id_riesgo);


--
-- Name: solicitudes_modelo_externo solicitudes_modelo_externo_pkey; Type: CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.solicitudes_modelo_externo
    ADD CONSTRAINT solicitudes_modelo_externo_pkey PRIMARY KEY (id_solicitud);


--
-- Name: cajas cajas_id_sucursal_codigo_key; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.cajas
    ADD CONSTRAINT cajas_id_sucursal_codigo_key UNIQUE (id_sucursal, codigo);


--
-- Name: cajas cajas_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.cajas
    ADD CONSTRAINT cajas_pkey PRIMARY KEY (id_caja);


--
-- Name: categorias categorias_nombre_key; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.categorias
    ADD CONSTRAINT categorias_nombre_key UNIQUE (nombre);


--
-- Name: categorias categorias_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.categorias
    ADD CONSTRAINT categorias_pkey PRIMARY KEY (id_categoria);


--
-- Name: clientes clientes_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.clientes
    ADD CONSTRAINT clientes_pkey PRIMARY KEY (id_cliente);


--
-- Name: devoluciones devoluciones_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.devoluciones
    ADD CONSTRAINT devoluciones_pkey PRIMARY KEY (id_devolucion);


--
-- Name: inventario inventario_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.inventario
    ADD CONSTRAINT inventario_pkey PRIMARY KEY (id_sucursal, id_producto);


--
-- Name: movimientos_inventario movimientos_inventario_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.movimientos_inventario
    ADD CONSTRAINT movimientos_inventario_pkey PRIMARY KEY (id_movimiento);


--
-- Name: pedidos_virtuales pedidos_virtuales_codigo_key; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.pedidos_virtuales
    ADD CONSTRAINT pedidos_virtuales_codigo_key UNIQUE (codigo);


--
-- Name: pedidos_virtuales pedidos_virtuales_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.pedidos_virtuales
    ADD CONSTRAINT pedidos_virtuales_pkey PRIMARY KEY (id_pedido);


--
-- Name: productos productos_codigo_barra_key; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.productos
    ADD CONSTRAINT productos_codigo_barra_key UNIQUE (codigo_barra);


--
-- Name: productos productos_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.productos
    ADD CONSTRAINT productos_pkey PRIMARY KEY (id_producto);


--
-- Name: proveedores proveedores_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.proveedores
    ADD CONSTRAINT proveedores_pkey PRIMARY KEY (id_proveedor);


--
-- Name: roles roles_nombre_key; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.roles
    ADD CONSTRAINT roles_nombre_key UNIQUE (nombre);


--
-- Name: roles roles_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.roles
    ADD CONSTRAINT roles_pkey PRIMARY KEY (id_rol);


--
-- Name: sucursales sucursales_nombre_key; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.sucursales
    ADD CONSTRAINT sucursales_nombre_key UNIQUE (nombre);


--
-- Name: sucursales sucursales_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.sucursales
    ADD CONSTRAINT sucursales_pkey PRIMARY KEY (id_sucursal);


--
-- Name: usuarios usuarios_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.usuarios
    ADD CONSTRAINT usuarios_pkey PRIMARY KEY (id_usuario);


--
-- Name: usuarios usuarios_username_key; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.usuarios
    ADD CONSTRAINT usuarios_username_key UNIQUE (username);


--
-- Name: venta_detalle venta_detalle_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.venta_detalle
    ADD CONSTRAINT venta_detalle_pkey PRIMARY KEY (id_detalle);


--
-- Name: ventas ventas_pkey; Type: CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.ventas
    ADD CONSTRAINT ventas_pkey PRIMARY KEY (id_venta);


--
-- Name: eventos eventos_pkey; Type: CONSTRAINT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.eventos
    ADD CONSTRAINT eventos_pkey PRIMARY KEY (id_evento);


--
-- Name: login_intentos login_intentos_pkey; Type: CONSTRAINT; Schema: audit; Owner: postgres
--

ALTER TABLE ONLY audit.login_intentos
    ADD CONSTRAINT login_intentos_pkey PRIMARY KEY (id_login);


--
-- Name: ambientes ambientes_nombre_key; Type: CONSTRAINT; Schema: gov; Owner: postgres
--

ALTER TABLE ONLY gov.ambientes
    ADD CONSTRAINT ambientes_nombre_key UNIQUE (nombre);


--
-- Name: ambientes ambientes_pkey; Type: CONSTRAINT; Schema: gov; Owner: postgres
--

ALTER TABLE ONLY gov.ambientes
    ADD CONSTRAINT ambientes_pkey PRIMARY KEY (id_ambiente);


--
-- Name: controles_seguridad controles_seguridad_codigo_key; Type: CONSTRAINT; Schema: gov; Owner: postgres
--

ALTER TABLE ONLY gov.controles_seguridad
    ADD CONSTRAINT controles_seguridad_codigo_key UNIQUE (codigo);


--
-- Name: controles_seguridad controles_seguridad_pkey; Type: CONSTRAINT; Schema: gov; Owner: postgres
--

ALTER TABLE ONLY gov.controles_seguridad
    ADD CONSTRAINT controles_seguridad_pkey PRIMARY KEY (id_control);


--
-- Name: versiones_base_datos versiones_base_datos_pkey; Type: CONSTRAINT; Schema: gov; Owner: postgres
--

ALTER TABLE ONLY gov.versiones_base_datos
    ADD CONSTRAINT versiones_base_datos_pkey PRIMARY KEY (id_version);


--
-- Name: versiones_base_datos versiones_base_datos_version_key; Type: CONSTRAINT; Schema: gov; Owner: postgres
--

ALTER TABLE ONLY gov.versiones_base_datos
    ADD CONSTRAINT versiones_base_datos_version_key UNIQUE (version);


--
-- Name: fuentes_externas fuentes_externas_nombre_key; Type: CONSTRAINT; Schema: integ; Owner: postgres
--

ALTER TABLE ONLY integ.fuentes_externas
    ADD CONSTRAINT fuentes_externas_nombre_key UNIQUE (nombre);


--
-- Name: fuentes_externas fuentes_externas_pkey; Type: CONSTRAINT; Schema: integ; Owner: postgres
--

ALTER TABLE ONLY integ.fuentes_externas
    ADD CONSTRAINT fuentes_externas_pkey PRIMARY KEY (id_fuente);


--
-- Name: sincronizaciones sincronizaciones_pkey; Type: CONSTRAINT; Schema: integ; Owner: postgres
--

ALTER TABLE ONLY integ.sincronizaciones
    ADD CONSTRAINT sincronizaciones_pkey PRIMARY KEY (id_sinc);


--
-- Name: alertas_operacionales alertas_operacionales_pkey; Type: CONSTRAINT; Schema: mon; Owner: postgres
--

ALTER TABLE ONLY mon.alertas_operacionales
    ADD CONSTRAINT alertas_operacionales_pkey PRIMARY KEY (id_alerta);


--
-- Name: metricas_sistema metricas_sistema_pkey; Type: CONSTRAINT; Schema: mon; Owner: postgres
--

ALTER TABLE ONLY mon.metricas_sistema
    ADD CONSTRAINT metricas_sistema_pkey PRIMARY KEY (id_metrica);


--
-- Name: umbral_alertas umbral_alertas_nombre_metrica_key; Type: CONSTRAINT; Schema: mon; Owner: postgres
--

ALTER TABLE ONLY mon.umbral_alertas
    ADD CONSTRAINT umbral_alertas_nombre_metrica_key UNIQUE (nombre_metrica);


--
-- Name: umbral_alertas umbral_alertas_pkey; Type: CONSTRAINT; Schema: mon; Owner: postgres
--

ALTER TABLE ONLY mon.umbral_alertas
    ADD CONSTRAINT umbral_alertas_pkey PRIMARY KEY (id_umbral);


--
-- Name: backup_configuracion_automatica backup_configuracion_automatica_pkey; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.backup_configuracion_automatica
    ADD CONSTRAINT backup_configuracion_automatica_pkey PRIMARY KEY (id_configuracion);


--
-- Name: backup_ejecuciones backup_ejecuciones_pkey; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.backup_ejecuciones
    ADD CONSTRAINT backup_ejecuciones_pkey PRIMARY KEY (id_backup);


--
-- Name: backup_politicas backup_politicas_nombre_key; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.backup_politicas
    ADD CONSTRAINT backup_politicas_nombre_key UNIQUE (nombre);


--
-- Name: backup_politicas backup_politicas_pkey; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.backup_politicas
    ADD CONSTRAINT backup_politicas_pkey PRIMARY KEY (id_politica);


--
-- Name: backup_verificaciones backup_verificaciones_pkey; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.backup_verificaciones
    ADD CONSTRAINT backup_verificaciones_pkey PRIMARY KEY (id_verificacion);


--
-- Name: destinos_backup destinos_backup_nombre_key; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.destinos_backup
    ADD CONSTRAINT destinos_backup_nombre_key UNIQUE (nombre);


--
-- Name: destinos_backup destinos_backup_pkey; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.destinos_backup
    ADD CONSTRAINT destinos_backup_pkey PRIMARY KEY (id_destino);


--
-- Name: estado_replicacion estado_replicacion_pkey; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.estado_replicacion
    ADD CONSTRAINT estado_replicacion_pkey PRIMARY KEY (id_estado);


--
-- Name: ha_nodos ha_nodos_nombre_key; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.ha_nodos
    ADD CONSTRAINT ha_nodos_nombre_key UNIQUE (nombre);


--
-- Name: ha_nodos ha_nodos_pkey; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.ha_nodos
    ADD CONSTRAINT ha_nodos_pkey PRIMARY KEY (id_nodo);


--
-- Name: politicas_retencion_backup politicas_retencion_backup_nombre_key; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.politicas_retencion_backup
    ADD CONSTRAINT politicas_retencion_backup_nombre_key UNIQUE (nombre);


--
-- Name: politicas_retencion_backup politicas_retencion_backup_pkey; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.politicas_retencion_backup
    ADD CONSTRAINT politicas_retencion_backup_pkey PRIMARY KEY (id_politica);


--
-- Name: pruebas_restauracion_empresarial pruebas_restauracion_empresarial_pkey; Type: CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.pruebas_restauracion_empresarial
    ADD CONSTRAINT pruebas_restauracion_empresarial_pkey PRIMARY KEY (id_prueba);


--
-- Name: anonimizaciones anonimizaciones_pkey; Type: CONSTRAINT; Schema: privacy; Owner: postgres
--

ALTER TABLE ONLY privacy.anonimizaciones
    ADD CONSTRAINT anonimizaciones_pkey PRIMARY KEY (id_anonimizacion);


--
-- Name: politicas_retencion_datos politicas_retencion_datos_esquema_tabla_tipo_dato_key; Type: CONSTRAINT; Schema: privacy; Owner: postgres
--

ALTER TABLE ONLY privacy.politicas_retencion_datos
    ADD CONSTRAINT politicas_retencion_datos_esquema_tabla_tipo_dato_key UNIQUE (esquema, tabla, tipo_dato);


--
-- Name: politicas_retencion_datos politicas_retencion_datos_pkey; Type: CONSTRAINT; Schema: privacy; Owner: postgres
--

ALTER TABLE ONLY privacy.politicas_retencion_datos
    ADD CONSTRAINT politicas_retencion_datos_pkey PRIMARY KEY (id_politica);


--
-- Name: solicitudes_privacidad solicitudes_privacidad_pkey; Type: CONSTRAINT; Schema: privacy; Owner: postgres
--

ALTER TABLE ONLY privacy.solicitudes_privacidad
    ADD CONSTRAINT solicitudes_privacidad_pkey PRIMARY KEY (id_solicitud);


--
-- Name: ejecuciones_pruebas ejecuciones_pruebas_pkey; Type: CONSTRAINT; Schema: qa; Owner: postgres
--

ALTER TABLE ONLY qa.ejecuciones_pruebas
    ADD CONSTRAINT ejecuciones_pruebas_pkey PRIMARY KEY (id_ejecucion);


--
-- Name: pruebas_seguridad pruebas_seguridad_codigo_key; Type: CONSTRAINT; Schema: qa; Owner: postgres
--

ALTER TABLE ONLY qa.pruebas_seguridad
    ADD CONSTRAINT pruebas_seguridad_codigo_key UNIQUE (codigo);


--
-- Name: pruebas_seguridad pruebas_seguridad_pkey; Type: CONSTRAINT; Schema: qa; Owner: postgres
--

ALTER TABLE ONLY qa.pruebas_seguridad
    ADD CONSTRAINT pruebas_seguridad_pkey PRIMARY KEY (id_prueba);


--
-- Name: reportes_generados reportes_generados_pkey; Type: CONSTRAINT; Schema: rpt; Owner: postgres
--

ALTER TABLE ONLY rpt.reportes_generados
    ADD CONSTRAINT reportes_generados_pkey PRIMARY KEY (id_reporte);


--
-- Name: configuracion_seguridad configuracion_seguridad_pkey; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.configuracion_seguridad
    ADD CONSTRAINT configuracion_seguridad_pkey PRIMARY KEY (clave);


--
-- Name: horarios_acceso horarios_acceso_pkey; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.horarios_acceso
    ADD CONSTRAINT horarios_acceso_pkey PRIMARY KEY (id_horario);


--
-- Name: horarios_acceso horarios_acceso_rol_dia_semana_hora_inicio_hora_fin_key; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.horarios_acceso
    ADD CONSTRAINT horarios_acceso_rol_dia_semana_hora_inicio_hora_fin_key UNIQUE (rol, dia_semana, hora_inicio, hora_fin);


--
-- Name: ip_bloqueadas ip_bloqueadas_pkey; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.ip_bloqueadas
    ADD CONSTRAINT ip_bloqueadas_pkey PRIMARY KEY (id_bloqueo);


--
-- Name: ip_permitidas ip_permitidas_pkey; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.ip_permitidas
    ADD CONSTRAINT ip_permitidas_pkey PRIMARY KEY (id_ip);


--
-- Name: password_historial password_historial_pkey; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.password_historial
    ADD CONSTRAINT password_historial_pkey PRIMARY KEY (id_historial);


--
-- Name: politica_password politica_password_pkey; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.politica_password
    ADD CONSTRAINT politica_password_pkey PRIMARY KEY (id_politica);


--
-- Name: rotaciones_secretos rotaciones_secretos_pkey; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.rotaciones_secretos
    ADD CONSTRAINT rotaciones_secretos_pkey PRIMARY KEY (id_rotacion);


--
-- Name: secretos_referenciados secretos_referenciados_nombre_key; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.secretos_referenciados
    ADD CONSTRAINT secretos_referenciados_nombre_key UNIQUE (nombre);


--
-- Name: secretos_referenciados secretos_referenciados_pkey; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.secretos_referenciados
    ADD CONSTRAINT secretos_referenciados_pkey PRIMARY KEY (id_secreto);


--
-- Name: sesiones_activas sesiones_activas_pkey; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.sesiones_activas
    ADD CONSTRAINT sesiones_activas_pkey PRIMARY KEY (id_sesion);


--
-- Name: usuario_mfa usuario_mfa_id_usuario_key; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.usuario_mfa
    ADD CONSTRAINT usuario_mfa_id_usuario_key UNIQUE (id_usuario);


--
-- Name: usuario_mfa usuario_mfa_pkey; Type: CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.usuario_mfa
    ADD CONSTRAINT usuario_mfa_pkey PRIMARY KEY (id_mfa);


--
-- Name: idx_alertas_negocio_pendientes; Type: INDEX; Schema: ai; Owner: postgres
--

CREATE INDEX idx_alertas_negocio_pendientes ON ai.alertas_negocio USING btree (atendida, fecha DESC);


--
-- Name: idx_alertas_seguridad_pendientes; Type: INDEX; Schema: ai; Owner: postgres
--

CREATE INDEX idx_alertas_seguridad_pendientes ON ai.alertas_seguridad USING btree (atendida, fecha DESC);


--
-- Name: idx_riesgos_acceso_fecha; Type: INDEX; Schema: ai; Owner: postgres
--

CREATE INDEX idx_riesgos_acceso_fecha ON ai.riesgos_acceso USING btree (fecha DESC);


--
-- Name: idx_riesgos_acceso_ip; Type: INDEX; Schema: ai; Owner: postgres
--

CREATE INDEX idx_riesgos_acceso_ip ON ai.riesgos_acceso USING btree (ip, fecha DESC);


--
-- Name: idx_riesgos_acceso_username; Type: INDEX; Schema: ai; Owner: postgres
--

CREATE INDEX idx_riesgos_acceso_username ON ai.riesgos_acceso USING btree (username, fecha DESC);


--
-- Name: idx_riesgos_venta_fecha; Type: INDEX; Schema: ai; Owner: postgres
--

CREATE INDEX idx_riesgos_venta_fecha ON ai.riesgos_venta USING btree (fecha DESC);


--
-- Name: idx_riesgos_venta_id_venta; Type: INDEX; Schema: ai; Owner: postgres
--

CREATE INDEX idx_riesgos_venta_id_venta ON ai.riesgos_venta USING btree (id_venta);


--
-- Name: idx_clientes_sucursal; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_clientes_sucursal ON app.clientes USING btree (id_sucursal_registro);


--
-- Name: idx_inventario_sucursal_stock; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_inventario_sucursal_stock ON app.inventario USING btree (id_sucursal, stock_actual);


--
-- Name: idx_movimientos_sucursal_fecha; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_movimientos_sucursal_fecha ON app.movimientos_inventario USING btree (id_sucursal, fecha DESC);


--
-- Name: idx_pedidos_virtuales_codigo; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_pedidos_virtuales_codigo ON app.pedidos_virtuales USING btree (codigo);


--
-- Name: idx_pedidos_virtuales_estado; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_pedidos_virtuales_estado ON app.pedidos_virtuales USING btree (estado);


--
-- Name: idx_productos_categoria; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_productos_categoria ON app.productos USING btree (id_categoria);


--
-- Name: idx_productos_nombre; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_productos_nombre ON app.productos USING btree (nombre);


--
-- Name: idx_usuarios_rol_sucursal; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_usuarios_rol_sucursal ON app.usuarios USING btree (id_rol, id_sucursal);


--
-- Name: idx_usuarios_username; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_usuarios_username ON app.usuarios USING btree (username);


--
-- Name: idx_venta_detalle_producto; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_venta_detalle_producto ON app.venta_detalle USING btree (id_producto);


--
-- Name: idx_ventas_cajero_fecha; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_ventas_cajero_fecha ON app.ventas USING btree (id_cajero, fecha DESC);


--
-- Name: idx_ventas_sucursal_fecha; Type: INDEX; Schema: app; Owner: postgres
--

CREATE INDEX idx_ventas_sucursal_fecha ON app.ventas USING btree (id_sucursal, fecha DESC);


--
-- Name: idx_audit_eventos_fecha; Type: INDEX; Schema: audit; Owner: postgres
--

CREATE INDEX idx_audit_eventos_fecha ON audit.eventos USING btree (fecha DESC);


--
-- Name: idx_audit_eventos_tabla; Type: INDEX; Schema: audit; Owner: postgres
--

CREATE INDEX idx_audit_eventos_tabla ON audit.eventos USING btree (tabla, operacion, fecha DESC);


--
-- Name: idx_audit_eventos_usuario; Type: INDEX; Schema: audit; Owner: postgres
--

CREATE INDEX idx_audit_eventos_usuario ON audit.eventos USING btree (usuario_app, fecha DESC);


--
-- Name: idx_ip_bloqueadas_ip_activa; Type: INDEX; Schema: sec; Owner: postgres
--

CREATE INDEX idx_ip_bloqueadas_ip_activa ON sec.ip_bloqueadas USING btree (ip, activa, bloqueada_hasta);


--
-- Name: idx_ip_permitidas_red_activa; Type: INDEX; Schema: sec; Owner: postgres
--

CREATE INDEX idx_ip_permitidas_red_activa ON sec.ip_permitidas USING btree (red, activa);


--
-- Name: ux_ip_permitidas_red_rol_sucursal; Type: INDEX; Schema: sec; Owner: postgres
--

CREATE UNIQUE INDEX ux_ip_permitidas_red_rol_sucursal ON sec.ip_permitidas USING btree (red, COALESCE(rol, ''::character varying), COALESCE(id_sucursal, 0));


--
-- Name: clientes audit_clientes; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER audit_clientes AFTER INSERT OR DELETE OR UPDATE ON app.clientes FOR EACH ROW EXECUTE FUNCTION audit.fn_auditar_cambios();


--
-- Name: inventario audit_inventario; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER audit_inventario AFTER INSERT OR DELETE OR UPDATE ON app.inventario FOR EACH ROW EXECUTE FUNCTION audit.fn_auditar_cambios();


--
-- Name: movimientos_inventario audit_movimientos_inventario; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER audit_movimientos_inventario AFTER INSERT OR DELETE OR UPDATE ON app.movimientos_inventario FOR EACH ROW EXECUTE FUNCTION audit.fn_auditar_cambios();


--
-- Name: productos audit_productos; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER audit_productos AFTER INSERT OR DELETE OR UPDATE ON app.productos FOR EACH ROW EXECUTE FUNCTION audit.fn_auditar_cambios();


--
-- Name: usuarios audit_usuarios; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER audit_usuarios AFTER INSERT OR DELETE OR UPDATE ON app.usuarios FOR EACH ROW EXECUTE FUNCTION audit.fn_auditar_cambios();


--
-- Name: venta_detalle audit_venta_detalle; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER audit_venta_detalle AFTER INSERT OR DELETE OR UPDATE ON app.venta_detalle FOR EACH ROW EXECUTE FUNCTION audit.fn_auditar_cambios();


--
-- Name: ventas audit_ventas; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER audit_ventas AFTER INSERT OR DELETE OR UPDATE ON app.ventas FOR EACH ROW EXECUTE FUNCTION audit.fn_auditar_cambios();


--
-- Name: clientes trg_clientes_updated_at; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER trg_clientes_updated_at BEFORE UPDATE ON app.clientes FOR EACH ROW EXECUTE FUNCTION app.fn_set_updated_at();


--
-- Name: productos trg_productos_updated_at; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER trg_productos_updated_at BEFORE UPDATE ON app.productos FOR EACH ROW EXECUTE FUNCTION app.fn_set_updated_at();


--
-- Name: proveedores trg_proveedores_updated_at; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER trg_proveedores_updated_at BEFORE UPDATE ON app.proveedores FOR EACH ROW EXECUTE FUNCTION app.fn_set_updated_at();


--
-- Name: inventario trg_stock_bajo; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER trg_stock_bajo AFTER UPDATE OF stock_actual ON app.inventario FOR EACH ROW EXECUTE FUNCTION ai.fn_alerta_stock_bajo();


--
-- Name: sucursales trg_sucursales_updated_at; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER trg_sucursales_updated_at BEFORE UPDATE ON app.sucursales FOR EACH ROW EXECUTE FUNCTION app.fn_set_updated_at();


--
-- Name: usuarios trg_usuarios_updated_at; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER trg_usuarios_updated_at BEFORE UPDATE ON app.usuarios FOR EACH ROW EXECUTE FUNCTION app.fn_set_updated_at();


--
-- Name: venta_detalle trg_venta_detalle_after; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER trg_venta_detalle_after AFTER INSERT ON app.venta_detalle FOR EACH ROW EXECUTE FUNCTION app.fn_venta_detalle_after();


--
-- Name: venta_detalle trg_venta_detalle_before; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER trg_venta_detalle_before BEFORE INSERT ON app.venta_detalle FOR EACH ROW EXECUTE FUNCTION app.fn_venta_detalle_before();


--
-- Name: ventas trg_ventas_updated_at; Type: TRIGGER; Schema: app; Owner: postgres
--

CREATE TRIGGER trg_ventas_updated_at BEFORE UPDATE ON app.ventas FOR EACH ROW EXECUTE FUNCTION app.fn_set_updated_at();


--
-- Name: eventos audit_eventos_append_only; Type: TRIGGER; Schema: audit; Owner: postgres
--

CREATE TRIGGER audit_eventos_append_only BEFORE DELETE OR UPDATE ON audit.eventos FOR EACH ROW EXECUTE FUNCTION audit.fn_bloquear_modificacion_auditoria();


--
-- Name: eventos audit_eventos_hash_before_insert; Type: TRIGGER; Schema: audit; Owner: postgres
--

CREATE TRIGGER audit_eventos_hash_before_insert BEFORE INSERT ON audit.eventos FOR EACH ROW EXECUTE FUNCTION audit.fn_eventos_hash_before_insert();


--
-- Name: login_intentos audit_login_append_only; Type: TRIGGER; Schema: audit; Owner: postgres
--

CREATE TRIGGER audit_login_append_only BEFORE DELETE OR UPDATE ON audit.login_intentos FOR EACH ROW EXECUTE FUNCTION audit.fn_bloquear_modificacion_auditoria();


--
-- Name: login_intentos trg_ai_login_intrusion; Type: TRIGGER; Schema: audit; Owner: postgres
--

CREATE TRIGGER trg_ai_login_intrusion AFTER INSERT ON audit.login_intentos FOR EACH ROW EXECUTE FUNCTION ai.fn_trg_login_intrusion();


--
-- Name: secretos_referenciados trg_calcular_proxima_rotacion_secreto; Type: TRIGGER; Schema: sec; Owner: postgres
--

CREATE TRIGGER trg_calcular_proxima_rotacion_secreto BEFORE INSERT OR UPDATE OF ultima_rotacion, rotacion_dias ON sec.secretos_referenciados FOR EACH ROW EXECUTE FUNCTION sec.fn_calcular_proxima_rotacion_secreto();


--
-- Name: alertas_negocio alertas_negocio_id_producto_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.alertas_negocio
    ADD CONSTRAINT alertas_negocio_id_producto_fkey FOREIGN KEY (id_producto) REFERENCES app.productos(id_producto);


--
-- Name: alertas_negocio alertas_negocio_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.alertas_negocio
    ADD CONSTRAINT alertas_negocio_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: alertas_seguridad alertas_seguridad_atendida_por_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.alertas_seguridad
    ADD CONSTRAINT alertas_seguridad_atendida_por_fkey FOREIGN KEY (atendida_por) REFERENCES app.usuarios(id_usuario);


--
-- Name: alertas_seguridad alertas_seguridad_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.alertas_seguridad
    ADD CONSTRAINT alertas_seguridad_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: alertas_seguridad alertas_seguridad_id_usuario_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.alertas_seguridad
    ADD CONSTRAINT alertas_seguridad_id_usuario_fkey FOREIGN KEY (id_usuario) REFERENCES app.usuarios(id_usuario);


--
-- Name: alertas_seguridad alertas_seguridad_id_venta_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.alertas_seguridad
    ADD CONSTRAINT alertas_seguridad_id_venta_fkey FOREIGN KEY (id_venta) REFERENCES app.ventas(id_venta);


--
-- Name: entrenamientos_modelo entrenamientos_modelo_id_modelo_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.entrenamientos_modelo
    ADD CONSTRAINT entrenamientos_modelo_id_modelo_fkey FOREIGN KEY (id_modelo) REFERENCES ai.modelos_ia(id_modelo);


--
-- Name: features_venta features_venta_id_venta_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.features_venta
    ADD CONSTRAINT features_venta_id_venta_fkey FOREIGN KEY (id_venta) REFERENCES app.ventas(id_venta) ON DELETE CASCADE;


--
-- Name: feedback_predicciones feedback_predicciones_id_prediccion_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.feedback_predicciones
    ADD CONSTRAINT feedback_predicciones_id_prediccion_fkey FOREIGN KEY (id_prediccion) REFERENCES ai.predicciones_modelo(id_prediccion) ON DELETE CASCADE;


--
-- Name: prediccion_demanda prediccion_demanda_id_producto_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.prediccion_demanda
    ADD CONSTRAINT prediccion_demanda_id_producto_fkey FOREIGN KEY (id_producto) REFERENCES app.productos(id_producto);


--
-- Name: prediccion_demanda prediccion_demanda_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.prediccion_demanda
    ADD CONSTRAINT prediccion_demanda_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: predicciones_modelo predicciones_modelo_id_modelo_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.predicciones_modelo
    ADD CONSTRAINT predicciones_modelo_id_modelo_fkey FOREIGN KEY (id_modelo) REFERENCES ai.modelos_ia(id_modelo);


--
-- Name: resultados_modelo_externo resultados_modelo_externo_id_solicitud_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.resultados_modelo_externo
    ADD CONSTRAINT resultados_modelo_externo_id_solicitud_fkey FOREIGN KEY (id_solicitud) REFERENCES ai.solicitudes_modelo_externo(id_solicitud) ON DELETE CASCADE;


--
-- Name: riesgos_acceso riesgos_acceso_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.riesgos_acceso
    ADD CONSTRAINT riesgos_acceso_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: riesgos_acceso riesgos_acceso_id_usuario_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.riesgos_acceso
    ADD CONSTRAINT riesgos_acceso_id_usuario_fkey FOREIGN KEY (id_usuario) REFERENCES app.usuarios(id_usuario);


--
-- Name: riesgos_venta riesgos_venta_id_cajero_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.riesgos_venta
    ADD CONSTRAINT riesgos_venta_id_cajero_fkey FOREIGN KEY (id_cajero) REFERENCES app.usuarios(id_usuario);


--
-- Name: riesgos_venta riesgos_venta_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.riesgos_venta
    ADD CONSTRAINT riesgos_venta_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: riesgos_venta riesgos_venta_id_venta_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.riesgos_venta
    ADD CONSTRAINT riesgos_venta_id_venta_fkey FOREIGN KEY (id_venta) REFERENCES app.ventas(id_venta);


--
-- Name: solicitudes_modelo_externo solicitudes_modelo_externo_id_modelo_fkey; Type: FK CONSTRAINT; Schema: ai; Owner: postgres
--

ALTER TABLE ONLY ai.solicitudes_modelo_externo
    ADD CONSTRAINT solicitudes_modelo_externo_id_modelo_fkey FOREIGN KEY (id_modelo) REFERENCES ai.modelos_ia(id_modelo);


--
-- Name: cajas cajas_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.cajas
    ADD CONSTRAINT cajas_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: clientes clientes_creado_por_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.clientes
    ADD CONSTRAINT clientes_creado_por_fkey FOREIGN KEY (creado_por) REFERENCES app.usuarios(id_usuario);


--
-- Name: clientes clientes_id_sucursal_registro_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.clientes
    ADD CONSTRAINT clientes_id_sucursal_registro_fkey FOREIGN KEY (id_sucursal_registro) REFERENCES app.sucursales(id_sucursal);


--
-- Name: devoluciones devoluciones_autorizado_por_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.devoluciones
    ADD CONSTRAINT devoluciones_autorizado_por_fkey FOREIGN KEY (autorizado_por) REFERENCES app.usuarios(id_usuario);


--
-- Name: devoluciones devoluciones_id_producto_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.devoluciones
    ADD CONSTRAINT devoluciones_id_producto_fkey FOREIGN KEY (id_producto) REFERENCES app.productos(id_producto);


--
-- Name: devoluciones devoluciones_id_venta_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.devoluciones
    ADD CONSTRAINT devoluciones_id_venta_fkey FOREIGN KEY (id_venta) REFERENCES app.ventas(id_venta);


--
-- Name: inventario inventario_id_producto_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.inventario
    ADD CONSTRAINT inventario_id_producto_fkey FOREIGN KEY (id_producto) REFERENCES app.productos(id_producto);


--
-- Name: inventario inventario_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.inventario
    ADD CONSTRAINT inventario_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: movimientos_inventario movimientos_inventario_id_producto_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.movimientos_inventario
    ADD CONSTRAINT movimientos_inventario_id_producto_fkey FOREIGN KEY (id_producto) REFERENCES app.productos(id_producto);


--
-- Name: movimientos_inventario movimientos_inventario_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.movimientos_inventario
    ADD CONSTRAINT movimientos_inventario_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: movimientos_inventario movimientos_inventario_realizado_por_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.movimientos_inventario
    ADD CONSTRAINT movimientos_inventario_realizado_por_fkey FOREIGN KEY (realizado_por) REFERENCES app.usuarios(id_usuario);


--
-- Name: productos productos_id_categoria_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.productos
    ADD CONSTRAINT productos_id_categoria_fkey FOREIGN KEY (id_categoria) REFERENCES app.categorias(id_categoria);


--
-- Name: productos productos_id_proveedor_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.productos
    ADD CONSTRAINT productos_id_proveedor_fkey FOREIGN KEY (id_proveedor) REFERENCES app.proveedores(id_proveedor);


--
-- Name: usuarios usuarios_id_rol_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.usuarios
    ADD CONSTRAINT usuarios_id_rol_fkey FOREIGN KEY (id_rol) REFERENCES app.roles(id_rol);


--
-- Name: usuarios usuarios_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.usuarios
    ADD CONSTRAINT usuarios_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: venta_detalle venta_detalle_id_producto_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.venta_detalle
    ADD CONSTRAINT venta_detalle_id_producto_fkey FOREIGN KEY (id_producto) REFERENCES app.productos(id_producto);


--
-- Name: venta_detalle venta_detalle_id_venta_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.venta_detalle
    ADD CONSTRAINT venta_detalle_id_venta_fkey FOREIGN KEY (id_venta) REFERENCES app.ventas(id_venta) ON DELETE CASCADE;


--
-- Name: ventas ventas_id_caja_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.ventas
    ADD CONSTRAINT ventas_id_caja_fkey FOREIGN KEY (id_caja) REFERENCES app.cajas(id_caja);


--
-- Name: ventas ventas_id_cajero_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.ventas
    ADD CONSTRAINT ventas_id_cajero_fkey FOREIGN KEY (id_cajero) REFERENCES app.usuarios(id_usuario);


--
-- Name: ventas ventas_id_cliente_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.ventas
    ADD CONSTRAINT ventas_id_cliente_fkey FOREIGN KEY (id_cliente) REFERENCES app.clientes(id_cliente);


--
-- Name: ventas ventas_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: app; Owner: postgres
--

ALTER TABLE ONLY app.ventas
    ADD CONSTRAINT ventas_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: sincronizaciones sincronizaciones_id_fuente_fkey; Type: FK CONSTRAINT; Schema: integ; Owner: postgres
--

ALTER TABLE ONLY integ.sincronizaciones
    ADD CONSTRAINT sincronizaciones_id_fuente_fkey FOREIGN KEY (id_fuente) REFERENCES integ.fuentes_externas(id_fuente);


--
-- Name: backup_configuracion_automatica backup_configuracion_automatica_ultimo_id_backup_fkey; Type: FK CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.backup_configuracion_automatica
    ADD CONSTRAINT backup_configuracion_automatica_ultimo_id_backup_fkey FOREIGN KEY (ultimo_id_backup) REFERENCES ops.backup_ejecuciones(id_backup);


--
-- Name: backup_ejecuciones backup_ejecuciones_id_politica_fkey; Type: FK CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.backup_ejecuciones
    ADD CONSTRAINT backup_ejecuciones_id_politica_fkey FOREIGN KEY (id_politica) REFERENCES ops.backup_politicas(id_politica);


--
-- Name: backup_verificaciones backup_verificaciones_id_backup_fkey; Type: FK CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.backup_verificaciones
    ADD CONSTRAINT backup_verificaciones_id_backup_fkey FOREIGN KEY (id_backup) REFERENCES ops.backup_ejecuciones(id_backup);


--
-- Name: estado_replicacion estado_replicacion_id_nodo_fkey; Type: FK CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.estado_replicacion
    ADD CONSTRAINT estado_replicacion_id_nodo_fkey FOREIGN KEY (id_nodo) REFERENCES ops.ha_nodos(id_nodo);


--
-- Name: pruebas_restauracion_empresarial pruebas_restauracion_empresarial_id_backup_fkey; Type: FK CONSTRAINT; Schema: ops; Owner: postgres
--

ALTER TABLE ONLY ops.pruebas_restauracion_empresarial
    ADD CONSTRAINT pruebas_restauracion_empresarial_id_backup_fkey FOREIGN KEY (id_backup) REFERENCES ops.backup_ejecuciones(id_backup);


--
-- Name: solicitudes_privacidad solicitudes_privacidad_id_cliente_fkey; Type: FK CONSTRAINT; Schema: privacy; Owner: postgres
--

ALTER TABLE ONLY privacy.solicitudes_privacidad
    ADD CONSTRAINT solicitudes_privacidad_id_cliente_fkey FOREIGN KEY (id_cliente) REFERENCES app.clientes(id_cliente);


--
-- Name: ejecuciones_pruebas ejecuciones_pruebas_id_prueba_fkey; Type: FK CONSTRAINT; Schema: qa; Owner: postgres
--

ALTER TABLE ONLY qa.ejecuciones_pruebas
    ADD CONSTRAINT ejecuciones_pruebas_id_prueba_fkey FOREIGN KEY (id_prueba) REFERENCES qa.pruebas_seguridad(id_prueba);


--
-- Name: reportes_generados reportes_generados_generado_por_fkey; Type: FK CONSTRAINT; Schema: rpt; Owner: postgres
--

ALTER TABLE ONLY rpt.reportes_generados
    ADD CONSTRAINT reportes_generados_generado_por_fkey FOREIGN KEY (generado_por) REFERENCES app.usuarios(id_usuario);


--
-- Name: ip_permitidas ip_permitidas_id_sucursal_fkey; Type: FK CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.ip_permitidas
    ADD CONSTRAINT ip_permitidas_id_sucursal_fkey FOREIGN KEY (id_sucursal) REFERENCES app.sucursales(id_sucursal);


--
-- Name: password_historial password_historial_id_usuario_fkey; Type: FK CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.password_historial
    ADD CONSTRAINT password_historial_id_usuario_fkey FOREIGN KEY (id_usuario) REFERENCES app.usuarios(id_usuario);


--
-- Name: rotaciones_secretos rotaciones_secretos_id_secreto_fkey; Type: FK CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.rotaciones_secretos
    ADD CONSTRAINT rotaciones_secretos_id_secreto_fkey FOREIGN KEY (id_secreto) REFERENCES sec.secretos_referenciados(id_secreto);


--
-- Name: sesiones_activas sesiones_activas_id_usuario_fkey; Type: FK CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.sesiones_activas
    ADD CONSTRAINT sesiones_activas_id_usuario_fkey FOREIGN KEY (id_usuario) REFERENCES app.usuarios(id_usuario);


--
-- Name: usuario_mfa usuario_mfa_id_usuario_fkey; Type: FK CONSTRAINT; Schema: sec; Owner: postgres
--

ALTER TABLE ONLY sec.usuario_mfa
    ADD CONSTRAINT usuario_mfa_id_usuario_fkey FOREIGN KEY (id_usuario) REFERENCES app.usuarios(id_usuario);


--
-- Name: clientes; Type: ROW SECURITY; Schema: app; Owner: postgres
--

ALTER TABLE app.clientes ENABLE ROW LEVEL SECURITY;

--
-- Name: inventario; Type: ROW SECURITY; Schema: app; Owner: postgres
--

ALTER TABLE app.inventario ENABLE ROW LEVEL SECURITY;

--
-- Name: movimientos_inventario; Type: ROW SECURITY; Schema: app; Owner: postgres
--

ALTER TABLE app.movimientos_inventario ENABLE ROW LEVEL SECURITY;

--
-- Name: clientes rls_clientes_insert; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_clientes_insert ON app.clientes FOR INSERT WITH CHECK (((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'CAJERO'::text])) AND ((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text])) OR (id_sucursal_registro = sec.current_sucursal_id()))));


--
-- Name: clientes rls_clientes_select; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_clientes_select ON app.clientes FOR SELECT USING ((sec.is_management_role() OR (id_sucursal_registro = sec.current_sucursal_id())));


--
-- Name: clientes rls_clientes_update; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_clientes_update ON app.clientes FOR UPDATE USING (((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'CAJERO'::text])) AND ((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text])) OR (id_sucursal_registro = sec.current_sucursal_id())))) WITH CHECK (((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'CAJERO'::text])) AND ((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text])) OR (id_sucursal_registro = sec.current_sucursal_id()))));


--
-- Name: inventario rls_inventario_insert; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_inventario_insert ON app.inventario FOR INSERT WITH CHECK (((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'ALMACENERO'::text])) AND ((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text])) OR (id_sucursal = sec.current_sucursal_id()))));


--
-- Name: inventario rls_inventario_modificar; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_inventario_modificar ON app.inventario FOR UPDATE USING (((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'ALMACENERO'::text])) AND ((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text])) OR (id_sucursal = sec.current_sucursal_id())))) WITH CHECK (((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'ALMACENERO'::text])) AND ((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text])) OR (id_sucursal = sec.current_sucursal_id()))));


--
-- Name: inventario rls_inventario_select; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_inventario_select ON app.inventario FOR SELECT USING ((sec.is_management_role() OR (id_sucursal = sec.current_sucursal_id())));


--
-- Name: movimientos_inventario rls_movimientos_insert; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_movimientos_insert ON app.movimientos_inventario FOR INSERT WITH CHECK (((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'CAJERO'::text, 'ALMACENERO'::text, 'SISTEMA_IA'::text])) AND ((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'SISTEMA_IA'::text])) OR (id_sucursal = sec.current_sucursal_id()))));


--
-- Name: movimientos_inventario rls_movimientos_select; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_movimientos_select ON app.movimientos_inventario FOR SELECT USING ((sec.is_management_role() OR (id_sucursal = sec.current_sucursal_id())));


--
-- Name: venta_detalle rls_venta_detalle_insert; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_venta_detalle_insert ON app.venta_detalle FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM app.ventas v
  WHERE ((v.id_venta = venta_detalle.id_venta) AND (sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'CAJERO'::text])) AND ((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text])) OR (v.id_sucursal = sec.current_sucursal_id()))))));


--
-- Name: venta_detalle rls_venta_detalle_select; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_venta_detalle_select ON app.venta_detalle FOR SELECT USING ((EXISTS ( SELECT 1
   FROM app.ventas v
  WHERE ((v.id_venta = venta_detalle.id_venta) AND (sec.is_management_role() OR (v.id_sucursal = sec.current_sucursal_id()))))));


--
-- Name: ventas rls_ventas_insert; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_ventas_insert ON app.ventas FOR INSERT WITH CHECK (((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'CAJERO'::text])) AND ((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text])) OR (id_sucursal = sec.current_sucursal_id()))));


--
-- Name: ventas rls_ventas_select; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_ventas_select ON app.ventas FOR SELECT USING ((sec.is_management_role() OR (id_sucursal = sec.current_sucursal_id())));


--
-- Name: ventas rls_ventas_update; Type: POLICY; Schema: app; Owner: postgres
--

CREATE POLICY rls_ventas_update ON app.ventas FOR UPDATE USING (((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text, 'CAJERO'::text])) AND ((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text])) OR (id_sucursal = sec.current_sucursal_id())))) WITH CHECK (((sec.current_rol() = ANY (ARRAY['ADMIN'::text, 'GERENTE_GENERAL'::text])) OR (id_sucursal = sec.current_sucursal_id())));


--
-- Name: venta_detalle; Type: ROW SECURITY; Schema: app; Owner: postgres
--

ALTER TABLE app.venta_detalle ENABLE ROW LEVEL SECURITY;

--
-- Name: ventas; Type: ROW SECURITY; Schema: app; Owner: postgres
--

ALTER TABLE app.ventas ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA ai; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA ai TO sm_backend;
GRANT USAGE ON SCHEMA ai TO sm_readonly;


--
-- Name: SCHEMA app; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA app TO sm_backend;
GRANT USAGE ON SCHEMA app TO sm_readonly;


--
-- Name: SCHEMA gov; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA gov TO sm_security_admin;
GRANT USAGE ON SCHEMA gov TO sm_reportes;


--
-- Name: SCHEMA integ; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA integ TO sm_security_admin;


--
-- Name: SCHEMA mon; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA mon TO sm_monitoring;
GRANT USAGE ON SCHEMA mon TO sm_security_admin;


--
-- Name: SCHEMA ops; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA ops TO sm_backup;
GRANT USAGE ON SCHEMA ops TO sm_security_admin;


--
-- Name: SCHEMA privacy; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA privacy TO sm_privacy;
GRANT USAGE ON SCHEMA privacy TO sm_security_admin;


--
-- Name: SCHEMA qa; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA qa TO sm_security_admin;


--
-- Name: SCHEMA rpt; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA rpt TO sm_backend;
GRANT USAGE ON SCHEMA rpt TO sm_reportes;
GRANT USAGE ON SCHEMA rpt TO sm_readonly;


--
-- Name: SCHEMA sec; Type: ACL; Schema: -; Owner: postgres
--

GRANT USAGE ON SCHEMA sec TO sm_backend;


--
-- Name: FUNCTION fn_chatbot_gerencial_resumen(p_desde date, p_hasta date); Type: ACL; Schema: ai; Owner: postgres
--

GRANT ALL ON FUNCTION ai.fn_chatbot_gerencial_resumen(p_desde date, p_hasta date) TO sm_backend;
GRANT ALL ON FUNCTION ai.fn_chatbot_gerencial_resumen(p_desde date, p_hasta date) TO sm_reportes;
GRANT ALL ON FUNCTION ai.fn_chatbot_gerencial_resumen(p_desde date, p_hasta date) TO sm_ai_service;


--
-- Name: FUNCTION fn_extraer_features_ventas(p_desde date, p_hasta date); Type: ACL; Schema: ai; Owner: postgres
--

GRANT ALL ON FUNCTION ai.fn_extraer_features_ventas(p_desde date, p_hasta date) TO sm_ai_service;
GRANT ALL ON FUNCTION ai.fn_extraer_features_ventas(p_desde date, p_hasta date) TO sm_security_admin;


--
-- Name: FUNCTION fn_generar_alertas_reposicion(); Type: ACL; Schema: ai; Owner: postgres
--

GRANT ALL ON FUNCTION ai.fn_generar_alertas_reposicion() TO sm_backend;


--
-- Name: FUNCTION fn_generar_alertas_reposicion_inteligente(); Type: ACL; Schema: ai; Owner: postgres
--

GRANT ALL ON FUNCTION ai.fn_generar_alertas_reposicion_inteligente() TO sm_backend;


--
-- Name: FUNCTION fn_generar_prediccion_demanda(p_dias integer); Type: ACL; Schema: ai; Owner: postgres
--

GRANT ALL ON FUNCTION ai.fn_generar_prediccion_demanda(p_dias integer) TO sm_backend;


--
-- Name: FUNCTION fn_recomendar_reposicion_inteligente(); Type: ACL; Schema: ai; Owner: postgres
--

GRANT ALL ON FUNCTION ai.fn_recomendar_reposicion_inteligente() TO sm_backend;
GRANT ALL ON FUNCTION ai.fn_recomendar_reposicion_inteligente() TO sm_reportes;


--
-- Name: FUNCTION fn_registrar_prediccion_fraude_avanzado(p_id_venta uuid); Type: ACL; Schema: ai; Owner: postgres
--

GRANT ALL ON FUNCTION ai.fn_registrar_prediccion_fraude_avanzado(p_id_venta uuid) TO sm_ai_service;
GRANT ALL ON FUNCTION ai.fn_registrar_prediccion_fraude_avanzado(p_id_venta uuid) TO sm_security_admin;


--
-- Name: FUNCTION fn_registrar_respuesta_modelo_externo(p_id_solicitud uuid, p_respuesta jsonb, p_score numeric, p_nivel text, p_explicacion jsonb); Type: ACL; Schema: ai; Owner: postgres
--

GRANT ALL ON FUNCTION ai.fn_registrar_respuesta_modelo_externo(p_id_solicitud uuid, p_respuesta jsonb, p_score numeric, p_nivel text, p_explicacion jsonb) TO sm_ai_service;
GRANT ALL ON FUNCTION ai.fn_registrar_respuesta_modelo_externo(p_id_solicitud uuid, p_respuesta jsonb, p_score numeric, p_nivel text, p_explicacion jsonb) TO sm_security_admin;


--
-- Name: FUNCTION fn_resumen_inteligente_ventas(p_desde date, p_hasta date); Type: ACL; Schema: ai; Owner: postgres
--

GRANT ALL ON FUNCTION ai.fn_resumen_inteligente_ventas(p_desde date, p_hasta date) TO sm_backend;
GRANT ALL ON FUNCTION ai.fn_resumen_inteligente_ventas(p_desde date, p_hasta date) TO sm_reportes;


--
-- Name: FUNCTION fn_solicitar_modelo_externo(p_nombre_modelo text, p_entidad_tipo text, p_entidad_id text, p_payload jsonb); Type: ACL; Schema: ai; Owner: postgres
--

GRANT ALL ON FUNCTION ai.fn_solicitar_modelo_externo(p_nombre_modelo text, p_entidad_tipo text, p_entidad_id text, p_payload jsonb) TO sm_ai_service;
GRANT ALL ON FUNCTION ai.fn_solicitar_modelo_externo(p_nombre_modelo text, p_entidad_tipo text, p_entidad_id text, p_payload jsonb) TO sm_security_admin;


--
-- Name: FUNCTION anular_venta(p_id_venta uuid, p_motivo text); Type: ACL; Schema: app; Owner: postgres
--

GRANT ALL ON FUNCTION app.anular_venta(p_id_venta uuid, p_motivo text) TO sm_backend;


--
-- Name: FUNCTION autenticar(p_username text, p_password text); Type: ACL; Schema: app; Owner: postgres
--

GRANT ALL ON FUNCTION app.autenticar(p_username text, p_password text) TO sm_backend;


--
-- Name: FUNCTION autenticar_seguro(p_username text, p_password text, p_ip inet, p_user_agent text, p_codigo_2fa text); Type: ACL; Schema: app; Owner: postgres
--

GRANT ALL ON FUNCTION app.autenticar_seguro(p_username text, p_password text, p_ip inet, p_user_agent text, p_codigo_2fa text) TO sm_backend;


--
-- Name: FUNCTION cambiar_password(p_username text, p_password_actual text, p_password_nueva text); Type: ACL; Schema: app; Owner: postgres
--

GRANT ALL ON FUNCTION app.cambiar_password(p_username text, p_password_actual text, p_password_nueva text) TO sm_backend;


--
-- Name: FUNCTION crear_cliente_seguro(p_nombres text, p_apellidos text, p_ci text, p_email text, p_telefono text); Type: ACL; Schema: app; Owner: postgres
--

GRANT ALL ON FUNCTION app.crear_cliente_seguro(p_nombres text, p_apellidos text, p_ci text, p_email text, p_telefono text) TO sm_backend;


--
-- Name: FUNCTION registrar_movimiento_manual(p_id_sucursal integer, p_id_producto integer, p_tipo text, p_cantidad numeric, p_descripcion text); Type: ACL; Schema: app; Owner: postgres
--

GRANT ALL ON FUNCTION app.registrar_movimiento_manual(p_id_sucursal integer, p_id_producto integer, p_tipo text, p_cantidad numeric, p_descripcion text) TO sm_backend;


--
-- Name: FUNCTION registrar_venta(p_id_caja integer, p_id_cliente uuid, p_metodo_pago text, p_descuento numeric, p_items jsonb); Type: ACL; Schema: app; Owner: postgres
--

GRANT ALL ON FUNCTION app.registrar_venta(p_id_caja integer, p_id_cliente uuid, p_metodo_pago text, p_descuento numeric, p_items jsonb) TO sm_backend;


--
-- Name: FUNCTION fn_resumen_postura_seguridad(); Type: ACL; Schema: gov; Owner: postgres
--

GRANT ALL ON FUNCTION gov.fn_resumen_postura_seguridad() TO sm_security_admin;
GRANT ALL ON FUNCTION gov.fn_resumen_postura_seguridad() TO sm_reportes;


--
-- Name: FUNCTION fn_capturar_metricas_basicas(); Type: ACL; Schema: mon; Owner: postgres
--

GRANT ALL ON FUNCTION mon.fn_capturar_metricas_basicas() TO sm_monitoring;
GRANT ALL ON FUNCTION mon.fn_capturar_metricas_basicas() TO sm_security_admin;


--
-- Name: FUNCTION fn_evaluar_alertas_operacionales(); Type: ACL; Schema: mon; Owner: postgres
--

GRANT ALL ON FUNCTION mon.fn_evaluar_alertas_operacionales() TO sm_monitoring;
GRANT ALL ON FUNCTION mon.fn_evaluar_alertas_operacionales() TO sm_security_admin;


--
-- Name: FUNCTION comando_backup_pg_dump(p_database text); Type: ACL; Schema: ops; Owner: postgres
--

GRANT ALL ON FUNCTION ops.comando_backup_pg_dump(p_database text) TO sm_backup;
GRANT ALL ON FUNCTION ops.comando_backup_pg_dump(p_database text) TO sm_security_admin;


--
-- Name: FUNCTION comando_backup_pgbackrest(p_stanza text); Type: ACL; Schema: ops; Owner: postgres
--

GRANT ALL ON FUNCTION ops.comando_backup_pgbackrest(p_stanza text) TO sm_backup;
GRANT ALL ON FUNCTION ops.comando_backup_pgbackrest(p_stanza text) TO sm_security_admin;


--
-- Name: FUNCTION registrar_backup_fin(p_id_backup uuid, p_exitoso boolean, p_hash_sha256 text, p_tamano_bytes bigint, p_mensaje text); Type: ACL; Schema: ops; Owner: postgres
--

GRANT ALL ON FUNCTION ops.registrar_backup_fin(p_id_backup uuid, p_exitoso boolean, p_hash_sha256 text, p_tamano_bytes bigint, p_mensaje text) TO sm_backup;


--
-- Name: FUNCTION registrar_backup_inicio(p_tipo text, p_ubicacion text, p_id_politica bigint); Type: ACL; Schema: ops; Owner: postgres
--

GRANT ALL ON FUNCTION ops.registrar_backup_inicio(p_tipo text, p_ubicacion text, p_id_politica bigint) TO sm_backup;


--
-- Name: FUNCTION registrar_prueba_restauracion(p_id_backup uuid, p_exitosa boolean, p_mensaje text); Type: ACL; Schema: ops; Owner: postgres
--

GRANT ALL ON FUNCTION ops.registrar_prueba_restauracion(p_id_backup uuid, p_exitosa boolean, p_mensaje text) TO sm_backup;


--
-- Name: FUNCTION fn_anonimizar_cliente(p_id_cliente uuid, p_motivo text); Type: ACL; Schema: privacy; Owner: postgres
--

GRANT ALL ON FUNCTION privacy.fn_anonimizar_cliente(p_id_cliente uuid, p_motivo text) TO sm_privacy;
GRANT ALL ON FUNCTION privacy.fn_anonimizar_cliente(p_id_cliente uuid, p_motivo text) TO sm_security_admin;


--
-- Name: FUNCTION fn_evaluar_clientes_para_anonimizar(p_fecha_corte date); Type: ACL; Schema: privacy; Owner: postgres
--

GRANT ALL ON FUNCTION privacy.fn_evaluar_clientes_para_anonimizar(p_fecha_corte date) TO sm_privacy;
GRANT ALL ON FUNCTION privacy.fn_evaluar_clientes_para_anonimizar(p_fecha_corte date) TO sm_security_admin;


--
-- Name: FUNCTION registrar_resultado_prueba(p_codigo text, p_resultado text, p_evidencia text, p_observacion text); Type: ACL; Schema: qa; Owner: postgres
--

GRANT ALL ON FUNCTION qa.registrar_resultado_prueba(p_codigo text, p_resultado text, p_evidencia text, p_observacion text) TO sm_security_admin;


--
-- Name: FUNCTION registrar_reporte(p_tipo text, p_formato text, p_parametros jsonb, p_confidencial boolean); Type: ACL; Schema: rpt; Owner: postgres
--

GRANT ALL ON FUNCTION rpt.registrar_reporte(p_tipo text, p_formato text, p_parametros jsonb, p_confidencial boolean) TO sm_backend;
GRANT ALL ON FUNCTION rpt.registrar_reporte(p_tipo text, p_formato text, p_parametros jsonb, p_confidencial boolean) TO sm_reportes;


--
-- Name: FUNCTION clear_app_context(); Type: ACL; Schema: sec; Owner: postgres
--

GRANT ALL ON FUNCTION sec.clear_app_context() TO sm_backend;


--
-- Name: FUNCTION finalizar_contexto_peticion(); Type: ACL; Schema: sec; Owner: postgres
--

GRANT ALL ON FUNCTION sec.finalizar_contexto_peticion() TO sm_backend;


--
-- Name: SEQUENCE alertas_negocio_id_alerta_seq; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE ai.alertas_negocio_id_alerta_seq TO sm_backend;


--
-- Name: SEQUENCE alertas_seguridad_id_alerta_seq; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE ai.alertas_seguridad_id_alerta_seq TO sm_backend;


--
-- Name: TABLE entrenamientos_modelo; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,INSERT,UPDATE ON TABLE ai.entrenamientos_modelo TO sm_ai_service;
GRANT SELECT,INSERT,UPDATE ON TABLE ai.entrenamientos_modelo TO sm_security_admin;


--
-- Name: TABLE features_venta; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,INSERT,UPDATE ON TABLE ai.features_venta TO sm_ai_service;
GRANT SELECT,INSERT,UPDATE ON TABLE ai.features_venta TO sm_security_admin;


--
-- Name: TABLE feedback_predicciones; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,INSERT,UPDATE ON TABLE ai.feedback_predicciones TO sm_ai_service;
GRANT SELECT,INSERT,UPDATE ON TABLE ai.feedback_predicciones TO sm_security_admin;


--
-- Name: TABLE modelos_ia; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,INSERT,UPDATE ON TABLE ai.modelos_ia TO sm_ai_service;
GRANT SELECT,INSERT,UPDATE ON TABLE ai.modelos_ia TO sm_security_admin;


--
-- Name: SEQUENCE prediccion_demanda_id_prediccion_seq; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE ai.prediccion_demanda_id_prediccion_seq TO sm_backend;


--
-- Name: SEQUENCE predicciones_externas_id_prediccion_seq; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE ai.predicciones_externas_id_prediccion_seq TO sm_backend;


--
-- Name: TABLE predicciones_modelo; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,INSERT,UPDATE ON TABLE ai.predicciones_modelo TO sm_ai_service;
GRANT SELECT,INSERT,UPDATE ON TABLE ai.predicciones_modelo TO sm_security_admin;


--
-- Name: TABLE resultados_modelo_externo; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,INSERT,UPDATE ON TABLE ai.resultados_modelo_externo TO sm_ai_service;
GRANT SELECT,INSERT,UPDATE ON TABLE ai.resultados_modelo_externo TO sm_security_admin;


--
-- Name: TABLE riesgos_acceso; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT ON TABLE ai.riesgos_acceso TO sm_security_admin;


--
-- Name: TABLE riesgos_venta; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT ON TABLE ai.riesgos_venta TO sm_security_admin;


--
-- Name: TABLE solicitudes_modelo_externo; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT,INSERT,UPDATE ON TABLE ai.solicitudes_modelo_externo TO sm_ai_service;
GRANT SELECT,INSERT,UPDATE ON TABLE ai.solicitudes_modelo_externo TO sm_security_admin;


--
-- Name: TABLE v_alertas_pendientes; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT ON TABLE ai.v_alertas_pendientes TO sm_backend;


--
-- Name: TABLE v_panel_ia_avanzada; Type: ACL; Schema: ai; Owner: postgres
--

GRANT SELECT ON TABLE ai.v_panel_ia_avanzada TO sm_ai_service;
GRANT SELECT ON TABLE ai.v_panel_ia_avanzada TO sm_security_admin;
GRANT SELECT ON TABLE ai.v_panel_ia_avanzada TO sm_reportes;


--
-- Name: SEQUENCE cajas_id_caja_seq; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE app.cajas_id_caja_seq TO sm_backend;


--
-- Name: TABLE categorias; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT ON TABLE app.categorias TO sm_backend;
GRANT SELECT ON TABLE app.categorias TO sm_readonly;


--
-- Name: SEQUENCE categorias_id_categoria_seq; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE app.categorias_id_categoria_seq TO sm_backend;


--
-- Name: SEQUENCE movimientos_inventario_id_movimiento_seq; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE app.movimientos_inventario_id_movimiento_seq TO sm_backend;


--
-- Name: TABLE productos; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT ON TABLE app.productos TO sm_backend;
GRANT SELECT ON TABLE app.productos TO sm_readonly;


--
-- Name: SEQUENCE productos_id_producto_seq; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE app.productos_id_producto_seq TO sm_backend;


--
-- Name: SEQUENCE proveedores_id_proveedor_seq; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE app.proveedores_id_proveedor_seq TO sm_backend;


--
-- Name: SEQUENCE roles_id_rol_seq; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE app.roles_id_rol_seq TO sm_backend;


--
-- Name: TABLE sucursales; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT ON TABLE app.sucursales TO sm_backend;
GRANT SELECT ON TABLE app.sucursales TO sm_readonly;


--
-- Name: SEQUENCE sucursales_id_sucursal_seq; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE app.sucursales_id_sucursal_seq TO sm_backend;


--
-- Name: TABLE v_clientes_seguro; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT ON TABLE app.v_clientes_seguro TO sm_backend;


--
-- Name: TABLE v_inventario_general; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT ON TABLE app.v_inventario_general TO sm_backend;
GRANT SELECT ON TABLE app.v_inventario_general TO sm_readonly;


--
-- Name: TABLE v_usuarios_seguro; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT ON TABLE app.v_usuarios_seguro TO sm_backend;


--
-- Name: TABLE v_ventas_resumen; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT ON TABLE app.v_ventas_resumen TO sm_backend;


--
-- Name: SEQUENCE venta_detalle_id_detalle_seq; Type: ACL; Schema: app; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE app.venta_detalle_id_detalle_seq TO sm_backend;


--
-- Name: TABLE ambientes; Type: ACL; Schema: gov; Owner: postgres
--

GRANT SELECT ON TABLE gov.ambientes TO sm_security_admin;
GRANT SELECT ON TABLE gov.ambientes TO sm_reportes;


--
-- Name: SEQUENCE ambientes_id_ambiente_seq; Type: ACL; Schema: gov; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE gov.ambientes_id_ambiente_seq TO sm_security_admin;
GRANT SELECT,USAGE ON SEQUENCE gov.ambientes_id_ambiente_seq TO sm_reportes;


--
-- Name: TABLE controles_seguridad; Type: ACL; Schema: gov; Owner: postgres
--

GRANT SELECT ON TABLE gov.controles_seguridad TO sm_security_admin;
GRANT SELECT ON TABLE gov.controles_seguridad TO sm_reportes;


--
-- Name: SEQUENCE controles_seguridad_id_control_seq; Type: ACL; Schema: gov; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE gov.controles_seguridad_id_control_seq TO sm_security_admin;
GRANT SELECT,USAGE ON SEQUENCE gov.controles_seguridad_id_control_seq TO sm_reportes;


--
-- Name: TABLE versiones_base_datos; Type: ACL; Schema: gov; Owner: postgres
--

GRANT SELECT ON TABLE gov.versiones_base_datos TO sm_security_admin;
GRANT SELECT ON TABLE gov.versiones_base_datos TO sm_reportes;


--
-- Name: SEQUENCE versiones_base_datos_id_version_seq; Type: ACL; Schema: gov; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE gov.versiones_base_datos_id_version_seq TO sm_security_admin;
GRANT SELECT,USAGE ON SEQUENCE gov.versiones_base_datos_id_version_seq TO sm_reportes;


--
-- Name: TABLE fuentes_externas; Type: ACL; Schema: integ; Owner: postgres
--

GRANT SELECT ON TABLE integ.fuentes_externas TO sm_security_admin;


--
-- Name: SEQUENCE fuentes_externas_id_fuente_seq; Type: ACL; Schema: integ; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE integ.fuentes_externas_id_fuente_seq TO sm_security_admin;


--
-- Name: TABLE sincronizaciones; Type: ACL; Schema: integ; Owner: postgres
--

GRANT SELECT ON TABLE integ.sincronizaciones TO sm_security_admin;


--
-- Name: SEQUENCE sincronizaciones_id_sinc_seq; Type: ACL; Schema: integ; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE integ.sincronizaciones_id_sinc_seq TO sm_security_admin;


--
-- Name: TABLE alertas_operacionales; Type: ACL; Schema: mon; Owner: postgres
--

GRANT SELECT,INSERT ON TABLE mon.alertas_operacionales TO sm_monitoring;
GRANT SELECT,INSERT ON TABLE mon.alertas_operacionales TO sm_security_admin;


--
-- Name: TABLE metricas_sistema; Type: ACL; Schema: mon; Owner: postgres
--

GRANT SELECT,INSERT ON TABLE mon.metricas_sistema TO sm_monitoring;
GRANT SELECT,INSERT ON TABLE mon.metricas_sistema TO sm_security_admin;


--
-- Name: SEQUENCE metricas_sistema_id_metrica_seq; Type: ACL; Schema: mon; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE mon.metricas_sistema_id_metrica_seq TO sm_monitoring;
GRANT SELECT,USAGE ON SEQUENCE mon.metricas_sistema_id_metrica_seq TO sm_security_admin;


--
-- Name: TABLE umbral_alertas; Type: ACL; Schema: mon; Owner: postgres
--

GRANT SELECT ON TABLE mon.umbral_alertas TO sm_monitoring;
GRANT SELECT ON TABLE mon.umbral_alertas TO sm_security_admin;


--
-- Name: SEQUENCE umbral_alertas_id_umbral_seq; Type: ACL; Schema: mon; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE mon.umbral_alertas_id_umbral_seq TO sm_monitoring;
GRANT SELECT,USAGE ON SEQUENCE mon.umbral_alertas_id_umbral_seq TO sm_security_admin;


--
-- Name: TABLE backup_ejecuciones; Type: ACL; Schema: ops; Owner: postgres
--

GRANT SELECT,INSERT,UPDATE ON TABLE ops.backup_ejecuciones TO sm_backup;


--
-- Name: TABLE v_dashboard_seguridad_operativa; Type: ACL; Schema: mon; Owner: postgres
--

GRANT SELECT ON TABLE mon.v_dashboard_seguridad_operativa TO sm_monitoring;
GRANT SELECT ON TABLE mon.v_dashboard_seguridad_operativa TO sm_security_admin;


--
-- Name: TABLE backup_politicas; Type: ACL; Schema: ops; Owner: postgres
--

GRANT SELECT ON TABLE ops.backup_politicas TO sm_backup;
GRANT SELECT ON TABLE ops.backup_politicas TO sm_security_admin;


--
-- Name: SEQUENCE backup_politicas_id_politica_seq; Type: ACL; Schema: ops; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE ops.backup_politicas_id_politica_seq TO sm_backup;
GRANT SELECT,USAGE ON SEQUENCE ops.backup_politicas_id_politica_seq TO sm_security_admin;


--
-- Name: TABLE backup_verificaciones; Type: ACL; Schema: ops; Owner: postgres
--

GRANT SELECT,INSERT,UPDATE ON TABLE ops.backup_verificaciones TO sm_backup;


--
-- Name: SEQUENCE backup_verificaciones_id_verificacion_seq; Type: ACL; Schema: ops; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE ops.backup_verificaciones_id_verificacion_seq TO sm_backup;
GRANT SELECT,USAGE ON SEQUENCE ops.backup_verificaciones_id_verificacion_seq TO sm_security_admin;


--
-- Name: TABLE v_estado_backups; Type: ACL; Schema: ops; Owner: postgres
--

GRANT SELECT ON TABLE ops.v_estado_backups TO sm_backup;
GRANT SELECT ON TABLE ops.v_estado_backups TO sm_security_admin;


--
-- Name: TABLE anonimizaciones; Type: ACL; Schema: privacy; Owner: postgres
--

GRANT SELECT,INSERT ON TABLE privacy.anonimizaciones TO sm_privacy;
GRANT SELECT,INSERT ON TABLE privacy.anonimizaciones TO sm_security_admin;


--
-- Name: TABLE politicas_retencion_datos; Type: ACL; Schema: privacy; Owner: postgres
--

GRANT SELECT ON TABLE privacy.politicas_retencion_datos TO sm_privacy;
GRANT SELECT ON TABLE privacy.politicas_retencion_datos TO sm_security_admin;
GRANT SELECT ON TABLE privacy.politicas_retencion_datos TO sm_reportes;


--
-- Name: SEQUENCE politicas_retencion_datos_id_politica_seq; Type: ACL; Schema: privacy; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE privacy.politicas_retencion_datos_id_politica_seq TO sm_privacy;
GRANT SELECT,USAGE ON SEQUENCE privacy.politicas_retencion_datos_id_politica_seq TO sm_security_admin;


--
-- Name: TABLE solicitudes_privacidad; Type: ACL; Schema: privacy; Owner: postgres
--

GRANT SELECT,INSERT,UPDATE ON TABLE privacy.solicitudes_privacidad TO sm_privacy;
GRANT SELECT,INSERT,UPDATE ON TABLE privacy.solicitudes_privacidad TO sm_security_admin;


--
-- Name: TABLE v_matriz_retencion; Type: ACL; Schema: privacy; Owner: postgres
--

GRANT SELECT ON TABLE privacy.v_matriz_retencion TO sm_privacy;
GRANT SELECT ON TABLE privacy.v_matriz_retencion TO sm_security_admin;
GRANT SELECT ON TABLE privacy.v_matriz_retencion TO sm_reportes;


--
-- Name: TABLE ejecuciones_pruebas; Type: ACL; Schema: qa; Owner: postgres
--

GRANT SELECT,INSERT ON TABLE qa.ejecuciones_pruebas TO sm_security_admin;


--
-- Name: TABLE pruebas_seguridad; Type: ACL; Schema: qa; Owner: postgres
--

GRANT SELECT ON TABLE qa.pruebas_seguridad TO sm_security_admin;
GRANT SELECT ON TABLE qa.pruebas_seguridad TO sm_reportes;


--
-- Name: SEQUENCE pruebas_seguridad_id_prueba_seq; Type: ACL; Schema: qa; Owner: postgres
--

GRANT SELECT,USAGE ON SEQUENCE qa.pruebas_seguridad_id_prueba_seq TO sm_security_admin;


--
-- Name: TABLE v_estado_pruebas_seguridad; Type: ACL; Schema: qa; Owner: postgres
--

GRANT SELECT ON TABLE qa.v_estado_pruebas_seguridad TO sm_security_admin;
GRANT SELECT ON TABLE qa.v_estado_pruebas_seguridad TO sm_reportes;


--
-- Name: TABLE reportes_generados; Type: ACL; Schema: rpt; Owner: postgres
--

GRANT SELECT,INSERT ON TABLE rpt.reportes_generados TO sm_backend;
GRANT SELECT,INSERT ON TABLE rpt.reportes_generados TO sm_reportes;


--
-- Name: TABLE v_reporte_alertas_ia; Type: ACL; Schema: rpt; Owner: postgres
--

GRANT SELECT ON TABLE rpt.v_reporte_alertas_ia TO sm_backend;
GRANT SELECT ON TABLE rpt.v_reporte_alertas_ia TO sm_reportes;
GRANT SELECT ON TABLE rpt.v_reporte_alertas_ia TO sm_readonly;


--
-- Name: TABLE v_reporte_cumplimiento_seguridad; Type: ACL; Schema: rpt; Owner: postgres
--

GRANT SELECT ON TABLE rpt.v_reporte_cumplimiento_seguridad TO sm_reportes;
GRANT SELECT ON TABLE rpt.v_reporte_cumplimiento_seguridad TO sm_security_admin;


--
-- Name: TABLE v_reporte_ha_backups; Type: ACL; Schema: rpt; Owner: postgres
--

GRANT SELECT ON TABLE rpt.v_reporte_ha_backups TO sm_reportes;
GRANT SELECT ON TABLE rpt.v_reporte_ha_backups TO sm_security_admin;


--
-- Name: TABLE v_reporte_inventario_critico; Type: ACL; Schema: rpt; Owner: postgres
--

GRANT SELECT ON TABLE rpt.v_reporte_inventario_critico TO sm_backend;
GRANT SELECT ON TABLE rpt.v_reporte_inventario_critico TO sm_reportes;
GRANT SELECT ON TABLE rpt.v_reporte_inventario_critico TO sm_readonly;


--
-- Name: TABLE v_reporte_monitoreo_seguridad; Type: ACL; Schema: rpt; Owner: postgres
--

GRANT SELECT ON TABLE rpt.v_reporte_monitoreo_seguridad TO sm_reportes;
GRANT SELECT ON TABLE rpt.v_reporte_monitoreo_seguridad TO sm_security_admin;


--
-- Name: TABLE v_reporte_privacidad_retencion; Type: ACL; Schema: rpt; Owner: postgres
--

GRANT SELECT ON TABLE rpt.v_reporte_privacidad_retencion TO sm_reportes;
GRANT SELECT ON TABLE rpt.v_reporte_privacidad_retencion TO sm_security_admin;


--
-- Name: TABLE v_reporte_seguridad; Type: ACL; Schema: rpt; Owner: postgres
--

GRANT SELECT ON TABLE rpt.v_reporte_seguridad TO sm_backend;
GRANT SELECT ON TABLE rpt.v_reporte_seguridad TO sm_reportes;
GRANT SELECT ON TABLE rpt.v_reporte_seguridad TO sm_readonly;


--
-- Name: TABLE v_reporte_ventas_diarias; Type: ACL; Schema: rpt; Owner: postgres
--

GRANT SELECT ON TABLE rpt.v_reporte_ventas_diarias TO sm_backend;
GRANT SELECT ON TABLE rpt.v_reporte_ventas_diarias TO sm_reportes;
GRANT SELECT ON TABLE rpt.v_reporte_ventas_diarias TO sm_readonly;


--
-- PostgreSQL database dump complete
--

\unrestrict t2BwTg0LJCv3PTtUaSG3Knc4mHOEHqLyV0dQEe2l8tElsyKkZypNiAPsDlcSZto

