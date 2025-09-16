-- Habilitar extensión PostGIS (si no está habilitada)
CREATE EXTENSION IF NOT EXISTS postgis;

-- =============================================================
-- TABLA: users
-- Almacena todos los usuarios: ciudadanos, recolectores y admin.
-- =============================================================
CREATE TABLE users (
    id SERIAL PRIMARY KEY,
    uid VARCHAR(255) UNIQUE NOT NULL, -- ID único del proveedor de autenticación (Google Auth)
    email VARCHAR(255) UNIQUE NOT NULL,
    display_name VARCHAR(255),
    photo_url TEXT,
    role VARCHAR(50) NOT NULL CHECK (role IN ('citizen', 'collector', 'admin')), -- Rol del usuario: ciudadano, recolector o administrador
    status VARCHAR(50) NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')), -- Estado del registro (solo aplica para recolectores; ciudadanos siempre "approved")
    phone_number VARCHAR(50), -- Teléfono del usuario (útil para recolectores)
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP,
    device_token TEXT, -- Token de notificación push (Firebase Cloud Messaging)
    last_known_location GEOGRAPHY(POINT, 4326), 
        -- Ubicación geográfica (lat/lng) en formato PostGIS. SRID 4326 = WGS84.
        -- Útil para ciudadanos (última solicitud) o para mostrar ubicación aproximada.
    is_active BOOLEAN DEFAULT TRUE, -- Indica si el usuario está activo/bloqueado
    CONSTRAINT chk_collector_status 
        CHECK (
            (role != 'collector') OR 
            (role = 'collector' AND status IN ('pending', 'approved', 'rejected'))
        )
        -- Asegura que solo los recolectores tengan estado "pending/approved/rejected"
);

COMMENT ON TABLE users IS 'Tabla principal de usuarios: ciudadanos, recolectores y administradores.';
COMMENT ON COLUMN users.uid IS 'Identificador único del proveedor de autenticación (Google).';
COMMENT ON COLUMN users.role IS 'Rol del usuario: citizen, collector, admin.';
COMMENT ON COLUMN users.status IS 'Estado de aprobación (solo relevante para recolectores).';
COMMENT ON COLUMN users.last_known_location IS 'Última ubicación registrada (formato PostGIS GEOGRAPHY).';
COMMENT ON COLUMN users.device_token IS 'Token para envío de notificaciones push.';

-- =============================================================
-- TABLA: pickup_requests
-- Solicitudes de recojo creadas por ciudadanos.
-- =============================================================
CREATE TABLE pickup_requests (
    id SERIAL PRIMARY KEY,
    citizen_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE, -- Ciudadano que solicitó el servicio
    collector_id INTEGER REFERENCES users(id) ON DELETE SET NULL, -- Recolector asignado (NULL al inicio)
    status VARCHAR(50) NOT NULL DEFAULT 'pending' 
        CHECK (status IN ('pending', 'assigned', 'completed', 'cancelled')),
    description TEXT, -- Descripción de la basura (orgánica, reciclable, voluminosa, etc.)
    address TEXT NOT NULL, -- Dirección textual para referencia humana
    location GEOGRAPHY(POINT, 4326) NOT NULL, -- Ubicación exacta de la solicitud (PostGIS)
    requested_at TIMESTAMP NOT NULL DEFAULT NOW(),
    assigned_at TIMESTAMP, -- Fecha/hora en que un recolector aceptó la solicitud
    completed_at TIMESTAMP, -- Fecha/hora en que se completó el recojo
    rating INTEGER CHECK (rating >= 1 AND rating <= 5), -- Calificación del ciudadano (1 a 5 estrellas)
    review TEXT, -- Comentario del ciudadano
    created_at TIMESTAMP NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE pickup_requests IS 'Solicitudes de recojo de basura creadas por ciudadanos.';
COMMENT ON COLUMN pickup_requests.citizen_id IS 'ID del ciudadano que realizó la solicitud.';
COMMENT ON COLUMN pickup_requests.collector_id IS 'ID del recolector asignado (NULL si no asignado).';
COMMENT ON COLUMN pickup_requests.location IS 'Ubicación geográfica exacta de la solicitud (PostGIS).';
COMMENT ON COLUMN pickup_requests.rating IS 'Calificación del servicio (1-5).';

-- Índice espacial para búsquedas rápidas por ubicación
CREATE INDEX idx_pickup_requests_location ON pickup_requests USING GIST (location);

-- =============================================================
-- TABLA: collector_locations
-- Ubicación en tiempo real de los recolectores (actualizada cada X seg).
-- =============================================================
CREATE TABLE collector_locations (
    collector_id INTEGER PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE, -- Un recolector = una ubicación activa
    location GEOGRAPHY(POINT, 4326) NOT NULL, -- Ubicación actual en tiempo real
    updated_at TIMESTAMP NOT NULL DEFAULT NOW(),
    is_online BOOLEAN NOT NULL DEFAULT TRUE, -- Indica si la app del recolector está activa y enviando ubicación
    heading REAL,      -- Dirección en grados (0-360)
    speed REAL,        -- Velocidad en m/s (opcional, si el GPS lo provee)
    accuracy REAL      -- Precisión en metros (opcional)
);

COMMENT ON TABLE collector_locations IS 'Ubicación en tiempo real de recolectores (actualizada por app móvil).';
COMMENT ON COLUMN collector_locations.location IS 'Ubicación geográfica actual del recolector.';
COMMENT ON COLUMN collector_locations.heading IS 'Dirección de movimiento en grados.';
COMMENT ON COLUMN collector_locations.speed IS 'Velocidad en metros por segundo.';
COMMENT ON COLUMN collector_locations.accuracy IS 'Precisión de la ubicación en metros.';

-- Índice espacial para consultas de cercanía
CREATE INDEX idx_collector_locations_location ON collector_locations USING GIST (location);

-- =============================================================
-- TABLA: notifications (Opcional, para historial dentro de la app)
-- =============================================================
CREATE TABLE notifications (
    id SERIAL PRIMARY KEY,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    title VARCHAR(255) NOT NULL,
    body TEXT NOT NULL,
    type VARCHAR(50) CHECK (type IN ('approval', 'assignment', 'completion', 'rating', 'system')),
    is_read BOOLEAN DEFAULT FALSE,
    related_id INTEGER,  -- Puede ser ID de pickup_request, user, etc.
    created_at TIMESTAMP NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE notifications IS 'Historial de notificaciones push y dentro de la app.';
COMMENT ON COLUMN notifications.related_id IS 'ID relacionado (ej: pickup_request.id o user.id).';

-- =============================================================
-- TABLA: app_config (Opcional, para configuraciones globales)
-- =============================================================
CREATE TABLE app_config (
    id SERIAL PRIMARY KEY,
    config_key VARCHAR(100) UNIQUE NOT NULL,
    config_value TEXT NOT NULL,
    description TEXT,
    updated_at TIMESTAMP DEFAULT NOW()
);

COMMENT ON TABLE app_config IS 'Configuraciones globales de la aplicación (actualizables sin deploy).';

-- Valores por defecto útiles
INSERT INTO app_config (config_key, config_value, description) VALUES
('collector_update_interval', '10', 'Intervalo en segundos para actualizar ubicación de recolectores.'),
('pickup_radius_meters', '500', 'Radio máximo en metros para asignar solicitudes a recolectores.'),
('max_requests_per_collector', '5', 'Máximo de solicitudes asignadas simultáneamente por recolector.');

-- =============================================================
-- VISTA: nearby_pickup_requests_for_collector
-- Vista útil para mostrar solicitudes pendientes dentro de un radio.
-- Uso: SELECT * FROM nearby_pickup_requests_for_collector WHERE collector_id = 123;
-- =============================================================
CREATE OR REPLACE VIEW nearby_pickup_requests_for_collector AS
SELECT
    pr.id,
    pr.citizen_id,
    pr.status,
    pr.description,
    pr.address,
    pr.location,
    ST_Distance(cl.location, pr.location) AS distance_meters,
    pr.requested_at,
    u.display_name AS citizen_name,
    u.phone_number AS citizen_phone
FROM pickup_requests pr
JOIN users u ON u.id = pr.citizen_id
CROSS JOIN collector_locations cl
WHERE pr.status = 'pending'
  AND ST_DWithin(cl.location, pr.location, 500)  -- 500 metros de radio
ORDER BY distance_meters ASC;

COMMENT ON VIEW nearby_pickup_requests_for_collector IS 'Muestra solicitudes pendientes dentro de 500m de cada recolector.';

-- =============================================================
-- FUNCIONES ÚTILES
-- =============================================================

-- Función para obtener solicitudes cercanas a una ubicación (lat, lng)
CREATE OR REPLACE FUNCTION get_nearby_requests(lat DOUBLE PRECISION, lng DOUBLE PRECISION, radius_meters INTEGER)
RETURNS TABLE (
    request_id INTEGER,
    citizen_name VARCHAR,
    address TEXT,
    distance_meters DOUBLE PRECISION,
    description TEXT
) AS $$
BEGIN
    RETURN QUERY
    SELECT
        pr.id AS request_id,
        u.display_name AS citizen_name,
        pr.address,
        ST_Distance(
            pr.location,
            ST_SetSRID(ST_MakePoint(lng, lat), 4326)::GEOGRAPHY
        ) AS distance_meters,
        pr.description
    FROM pickup_requests pr
    JOIN users u ON u.id = pr.citizen_id
    WHERE pr.status = 'pending'
      AND ST_DWithin(
            pr.location,
            ST_SetSRID(ST_MakePoint(lng, lat), 4326)::GEOGRAPHY,
            radius_meters
          )
    ORDER BY distance_meters ASC;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION get_nearby_requests IS 'Devuelve solicitudes pendientes dentro de un radio (metros) desde una coordenada.';

-- =============================================================
-- PERMISOS Y ROL DE LECTURA (OPCIONAL PARA PRODUCCIÓN)
-- =============================================================
-- CREATE ROLE readaccess;
-- GRANT CONNECT ON DATABASE tu_basedatos TO readaccess;
-- GRANT USAGE ON SCHEMA public TO readaccess;
-- GRANT SELECT ON ALL TABLES IN SCHEMA public TO readaccess;
-- ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO readaccess;

-- =============================================================
-- DATOS DE PRUEBA (OPCIONAL)
-- =============================================================
/*
INSERT INTO users (uid, email, display_name, role, status, phone_number, last_known_location)
VALUES
('user_citizen_001', 'ciudadano@ejemplo.com', 'Juan Pérez', 'citizen', 'approved', '+51900000001', ST_SetSRID(ST_MakePoint(-77.0428, -12.0464), 4326)::GEOGRAPHY),
('user_collector_001', 'recolector@ejemplo.com', 'Carlos Ruiz', 'collector', 'approved', '+51900000002', ST_SetSRID(ST_MakePoint(-77.0400, -12.0400), 4326)::GEOGRAPHY),
('admin_001', 'admin@ejemplo.com', 'Admin Master', 'admin', 'approved', NULL, NULL);

INSERT INTO pickup_requests (citizen_id, status, description, address, location)
VALUES
(1, 'pending', 'Basura orgánica acumulada', 'Av. Principal 123', ST_SetSRID(ST_MakePoint(-77.0430, -12.0460), 4326)::GEOGRAPHY);

INSERT INTO collector_locations (collector_id, location, is_online, heading, speed, accuracy)
VALUES
(2, ST_SetSRID(ST_MakePoint(-77.0410, -12.0450), 4326)::GEOGRAPHY, TRUE, 90.0, 1.2, 5.0);
*/

-- ✅ ¡ESQUEMA CREADO CON ÉXITO!
-- Ahora puedes usar consultas espaciales como:
-- SELECT * FROM get_nearby_requests(-12.0450, -77.0410, 1000);
-- o
-- SELECT * FROM nearby_pickup_requests_for_collector;