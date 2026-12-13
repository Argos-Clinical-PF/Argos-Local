#!/usr/bin/env bash
set -euo pipefail

REGION="${AWS_REGION:-us-east-1}"
PARAM_PREFIX="/argos/mvp"
APP_DIR="${APP_DIR:-/home/ec2-user/argos}"

: "${BACKEND_TAG:?BACKEND_TAG es obligatorio}"
: "${FRONTEND_TAG:?FRONTEND_TAG es obligatorio}"
: "${TRANSCRIPCION_TAG:?TRANSCRIPCION_TAG es obligatorio}"
: "${EMOCIONES_TAG:?EMOCIONES_TAG es obligatorio}"

# Un deploy reinicia contenedores: con una sesión en vivo corta la transcripción y puede hacer
# perder partes de la grabación. Se consulta el mismo gate que usa el apagado de la EC2 antes de
# tocar nada. Si el backend no responde, no hay sesión en vivo que proteger y se sigue.
# Sale con 75 para que el workflow distinga "bloqueado" de "falló" y no revierta ni apague.
if [ "${FORZAR_DESPLIEGUE:-false}" != "true" ] \
  && [ "$(docker inspect -f '{{.State.Running}}' argos-backend 2>/dev/null)" = "true" ]; then
  if SEGURIDAD="$(docker exec argos-backend wget -qO- -T 10 http://localhost:8080/api/health/deployment-safety 2>/dev/null)"; then
    if ! grep -q '"seguro":true' <<<"$SEGURIDAD"; then
      echo "Despliegue cancelado: hay trabajo clínico activo (sesiones, cargas o jobs post-sesión)."
      echo "$SEGURIDAD"
      echo "Reintentar cuando termine, o relanzar Release MVP con forzar=true."
      exit 75
    fi
  else
    echo "Aviso: el backend no respondió deployment-safety; se despliega igual."
  fi
fi

get_parameter() {
  aws ssm get-parameter \
    --region "$REGION" \
    --name "$PARAM_PREFIX/$1" \
    --with-decryption \
    --query "Parameter.Value" \
    --output text
}

get_parameter_optional() {
  aws ssm get-parameter \
    --region "$REGION" \
    --name "$PARAM_PREFIX/$1" \
    --with-decryption \
    --query "Parameter.Value" \
    --output text 2>/dev/null || true
}

get_parameter_config() {
  local valor
  if ! valor="$(get_parameter "$1" 2>&1)"; then
    if [[ "$valor" != *ParameterNotFound* ]]; then
      echo "Despliegue cancelado: no se pudo leer $PARAM_PREFIX/$1." >&2
      return 78
    fi
    valor=""
  fi
  printf '%s' "$valor"
}

COPILOTO_HABILITADO="$(get_parameter_optional copiloto-agente-habilitado)"
COPILOTO_HABILITADO="${COPILOTO_HABILITADO:-false}"
if [ "$COPILOTO_HABILITADO" != "true" ] && [ "$COPILOTO_HABILITADO" != "false" ]; then
  echo "Despliegue cancelado: copiloto-agente-habilitado debe ser true o false."
  exit 78
fi

IA_PROVEEDOR_VALUE="$(get_parameter ia-proveedor)" \
  || { echo "Despliegue cancelado: no se pudo leer $PARAM_PREFIX/ia-proveedor."; exit 78; }
if [ "$IA_PROVEEDOR_VALUE" != "BEDROCK" ]; then
  echo "Despliegue cancelado: $PARAM_PREFIX/ia-proveedor es '$IA_PROVEEDOR_VALUE' y debe ser BEDROCK."
  exit 78
fi

IA_AUTORIZADOR_CLAVE_PUBLICA=""
IA_SALIDA_PROFESIONALES=""
if ! IA_SALIDA_AISLADA="$(get_parameter ia-salida-aislada 2>&1)"; then
  if [[ "$IA_SALIDA_AISLADA" != *ParameterNotFound* ]]; then
    echo "Despliegue cancelado: no se pudo leer la activación de la salida a IA."
    exit 78
  fi
  IA_SALIDA_AISLADA=false
fi
case "$IA_SALIDA_AISLADA" in
  true)
    if ! IA_AUTORIZADOR_CLAVE_PUBLICA="$(get_parameter ia-autorizador-clave-publica 2>/dev/null)" ||
      [[ ! "$IA_AUTORIZADOR_CLAVE_PUBLICA" =~ ^[A-Za-z0-9_-]{59}$ ]]; then
      echo "Despliegue cancelado: la clave pública del autorizador de IA falta o es inválida."
      exit 78
    fi
    if ! IA_SALIDA_PROFESIONALES="$(get_parameter ia-salida-profesionales 2>/dev/null)"; then
      echo "Despliegue cancelado: falta definir el alcance de la salida a IA."
      exit 78
    fi
    if [ "$IA_SALIDA_PROFESIONALES" = "todos" ]; then
      IA_SALIDA_PROFESIONALES=""
    elif [[ ! "$IA_SALIDA_PROFESIONALES" =~ ^[0-9a-f-]{36}(,[0-9a-f-]{36})*$ ]]; then
      echo "Despliegue cancelado: el alcance de la salida a IA es inválido."
      exit 78
    fi
    ;;
  false) ;;
  *)
    echo "Despliegue cancelado: ia-salida-aislada debe ser true o false."
    exit 78
    ;;
esac
COPILOTO_MODO="$(get_parameter_config copiloto-modo)"
COPILOTO_MODO="${COPILOTO_MODO:-CLASICO}"
COPILOTO_MODO_PROFESIONALES="$(get_parameter_config copiloto-modo-profesionales)"
[ "$COPILOTO_MODO_PROFESIONALES" = "todos" ] && COPILOTO_MODO_PROFESIONALES=""
COPILOTO_EDICION_AMPLIADA="$(get_parameter_config copiloto-edicion-ampliada)"
COPILOTO_EDICION_AMPLIADA="${COPILOTO_EDICION_AMPLIADA:-false}"
COPILOTO_PATRONES_A_PEDIDO="$(get_parameter_config copiloto-patrones-a-pedido)"
COPILOTO_PATRONES_A_PEDIDO="${COPILOTO_PATRONES_A_PEDIDO:-false}"
COPILOTO_ESPERA_SINCRONA="$(get_parameter_config copiloto-espera-sincrona-segundos)"
COPILOTO_ESPERA_SINCRONA="${COPILOTO_ESPERA_SINCRONA:-20}"
IA_SALIDA_ADMITE_RAZONAMIENTO="$(get_parameter_config ia-salida-admite-razonamiento)"
IA_SALIDA_ADMITE_RAZONAMIENTO="${IA_SALIDA_ADMITE_RAZONAMIENTO:-false}"
if [[ ! "$COPILOTO_MODO" =~ ^(CLASICO|RAZONAMIENTO)$
      || ! "$COPILOTO_MODO_PROFESIONALES" =~ ^([0-9a-f-]{36}(,[0-9a-f-]{36})*)?$
      || ! "$COPILOTO_EDICION_AMPLIADA" =~ ^(true|false)$
      || ! "$COPILOTO_PATRONES_A_PEDIDO" =~ ^(true|false)$
      || ! "$COPILOTO_ESPERA_SINCRONA" =~ ^([1-9]|[1-5][0-9]|60)$
      || ! "$IA_SALIDA_ADMITE_RAZONAMIENTO" =~ ^(true|false)$ ]]; then
  echo "Despliegue cancelado: configuración inválida del Copiloto."
  exit 78
fi
if [[ "$COPILOTO_MODO" = RAZONAMIENTO && "$IA_SALIDA_AISLADA" = true && "$IA_SALIDA_ADMITE_RAZONAMIENTO" != true ]]; then
  echo "Despliegue cancelado: el modo RAZONAMIENTO requiere ia-salida-admite-razonamiento=true con la salida aislada."
  exit 78
fi
MODELO_NOTA="$(get_parameter ia-bedrock-modelo-nota)" \
  || { echo "Despliegue cancelado: no se pudo leer $PARAM_PREFIX/ia-bedrock-modelo-nota."; exit 78; }
if [ "$MODELO_NOTA" != "us.anthropic.claude-sonnet-4-6" ]; then
  echo "Despliegue cancelado: $PARAM_PREFIX/ia-bedrock-modelo-nota no coincide con el perfil de nota permitido en IAM."
  exit 78
fi
MODELO_TEMAS="$(get_parameter ia-bedrock-modelo-temas)" \
  || { echo "Despliegue cancelado: no se pudo leer $PARAM_PREFIX/ia-bedrock-modelo-temas."; exit 78; }
if [ "$MODELO_TEMAS" != "us.anthropic.claude-sonnet-4-6" ]; then
  echo "Despliegue cancelado: $PARAM_PREFIX/ia-bedrock-modelo-temas no coincide con el perfil de temas permitido en IAM."
  exit 78
fi

if ! PORTAL_EMAIL_INDEX_KEY="$(get_parameter portal-email-index-key 2>&1)"; then
  if [[ "$PORTAL_EMAIL_INDEX_KEY" != *ParameterNotFound* ]]; then
    echo "Despliegue cancelado: no se pudo leer la clave del índice de correo del portal."
    exit 78
  fi
  PORTAL_EMAIL_INDEX_KEY=""
elif [[ ! "$PORTAL_EMAIL_INDEX_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
  echo "Despliegue cancelado: la clave del índice de correo del portal tiene un formato inválido."
  exit 78
fi

if ! PORTAL_EMAIL_SOLO_INDICE="$(get_parameter portal-email-solo-indice 2>&1)"; then
  if [[ "$PORTAL_EMAIL_SOLO_INDICE" != *ParameterNotFound* ]]; then
    echo "Despliegue cancelado: no se pudo leer el modo del correo del portal."
    exit 78
  fi
  PORTAL_EMAIL_SOLO_INDICE=false
fi
if [[ "$PORTAL_EMAIL_SOLO_INDICE" != true && "$PORTAL_EMAIL_SOLO_INDICE" != false ]]; then
  echo "Despliegue cancelado: el modo del correo del portal debe ser true o false."
  exit 78
fi
if [[ "$PORTAL_EMAIL_SOLO_INDICE" == true && -z "$PORTAL_EMAIL_INDEX_KEY" ]]; then
  echo "Despliegue cancelado: el modo solo índice exige la clave de correo del portal."
  exit 78
fi

TOKENIZACION_COGNITO="$(get_parameter_optional tokenizacion-cliente-cognito)"
TOKENIZACION_PROFESIONALES="$(get_parameter_optional tokenizacion-profesionales)"
TOKENIZACION_INTERNA="$(get_parameter_config tokenizacion-interna)"
if [[ "$TOKENIZACION_INTERNA" != true && -f "$APP_DIR/.env" ]] &&
    grep -Fxq 'ARGOS_TOKENIZACION_INTERNA=true' "$APP_DIR/.env"; then
  echo "Despliegue cancelado: el modo interno activo no puede deshabilitarse mediante este despliegue."
  exit 78
fi
TOKENIZACION_INTERNA="${TOKENIZACION_INTERNA:-false}"
TOKENIZACION_MIGRACION="$(get_parameter_config tokenizacion-migracion)"
TOKENIZACION_MIGRACION="${TOKENIZACION_MIGRACION:-false}"
if [[ ! "$TOKENIZACION_INTERNA" =~ ^(true|false)$ || ! "$TOKENIZACION_MIGRACION" =~ ^(true|false)$ ]]; then
  echo "Despliegue cancelado: Configuración inválida de tokenización interna."
  exit 78
fi
if [[ "$TOKENIZACION_MIGRACION" = true && "$TOKENIZACION_INTERNA" != true ]]; then
  echo "Despliegue cancelado: La migración automática requiere tokenización interna."
  exit 78
fi
TOKENIZACION_PERFIL=""
if [[ "$TOKENIZACION_INTERNA" = true ]]; then
  TOKENIZACION_PERFIL="tokenizacion-produccion"
elif [[ -n "$TOKENIZACION_COGNITO" || -n "$TOKENIZACION_PROFESIONALES" ]]; then
  if [[ ! "$TOKENIZACION_COGNITO" =~ ^[a-z0-9]{1,128}$ || ! "$TOKENIZACION_PROFESIONALES" =~ ^[0-9a-f-]{36}(,[0-9a-f-]{36})*$ ]]; then
    echo "Configuración incompleta o inválida de tokenización."
    exit 1
  fi
  TOKENIZACION_PERFIL="tokenizacion-produccion"
fi


# El workflow deja el bundle nuevo en entrante/ y recién acá, pasado el gate, reemplaza los archivos
# de la app: un deploy cancelado no deja un Caddyfile o un compose sin desplegar que el próximo
# arranque del gateway o un restaurar-respaldo.sh tomarían con el .env viejo.
ORIGEN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ "$ORIGEN" != "$APP_DIR" ]; then
  mkdir -p "$APP_DIR"
  cp "$ORIGEN"/docker-compose.prod.yml "$ORIGEN"/Caddyfile "$ORIGEN"/Caddyfile.modelos "$ORIGEN"/deploy-mvp.sh "$ORIGEN"/refresh-ip-certificate.sh "$APP_DIR"/
  chmod 700 "$APP_DIR"/deploy-mvp.sh "$APP_DIR"/refresh-ip-certificate.sh
fi

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
ECR_REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"

mkdir -p "$APP_DIR"
cd "$APP_DIR"

IMDS_TOKEN="$(curl --fail --silent --show-error --request PUT \
  --header 'X-aws-ec2-metadata-token-ttl-seconds: 60' \
  http://169.254.169.254/latest/api/token)"
PUBLIC_IP="$(curl --fail --silent --show-error \
  --header "X-aws-ec2-metadata-token: $IMDS_TOKEN" \
  http://169.254.169.254/latest/meta-data/public-ipv4)"

DIARIZACION_ENABLED="$(get_parameter_optional diarizacion-enabled)"
DIARIZACION_ENABLED="${DIARIZACION_ENABLED:-false}"
ESPERA_ASIGNACION_HORAS="$(get_parameter_optional espera-asignacion-horas)"
ESPERA_ASIGNACION_HORAS="${ESPERA_ASIGNACION_HORAS:-24}"
RASTREO_HABILITADO="$(get_parameter_optional emociones-rastreo-habilitado)"
RASTREO_HABILITADO="${RASTREO_HABILITADO:-false}"
RASTREO_PILOTO="$(get_parameter_optional emociones-rastreo-piloto)"
RASTREO_CONFIRMACION="$(get_parameter_optional emociones-rastreo-confirmacion)"
RASTREO_CONFIRMACION="${RASTREO_CONFIRMACION:-AUTOMATICA}"

umask 077
{
  printf 'ECR_REGISTRY=%s\n' "$ECR_REGISTRY"
  printf 'BACKEND_TAG=%s\n' "$BACKEND_TAG"
  printf 'FRONTEND_TAG=%s\n' "$FRONTEND_TAG"
  printf 'TRANSCRIPCION_TAG=%s\n' "$TRANSCRIPCION_TAG"
  printf 'EMOCIONES_TAG=%s\n' "$EMOCIONES_TAG"
  PUBLIC_BASE_URL="$(get_parameter public-base-url)"
  ORIGIN_BASE_URL="$(get_parameter_optional origin-base-url)"
  ORIGIN_BASE_URL="${ORIGIN_BASE_URL:-$PUBLIC_BASE_URL}"
  if [ "$ORIGIN_BASE_URL" = "https://$PUBLIC_IP" ]; then
    ORIGIN_BASE_URL="https://${PUBLIC_IP//./-}.sslip.io"
  fi
  printf 'PUBLIC_BASE_URL=%s\n' "$PUBLIC_BASE_URL"
  printf 'PUBLIC_HOST=%s\n' "${ORIGIN_BASE_URL#https://}"
  printf 'PUBLIC_IP=%s\n' "$PUBLIC_IP"
  if [ "$ORIGIN_BASE_URL" = "$PUBLIC_BASE_URL" ]; then
    printf 'CORS_ALLOWED_ORIGINS=%s,https://%s\n' "$PUBLIC_BASE_URL" "$PUBLIC_IP"
  else
    printf 'CORS_ALLOWED_ORIGINS=%s,%s,https://%s\n' \
      "$PUBLIC_BASE_URL" "$ORIGIN_BASE_URL" "$PUBLIC_IP"
  fi
  # Sala ARGOS (ADR-041): rtc.<dominio> apunta a la Elastic IP (Terraform). Con las claves en SSM se
  # activa el servicio livekit y el backend firma los accesos; sin ellas, solo videollamada externa.
  RTC_HOST="$(get_parameter_optional rtc-host)"
  RTC_HOST="${RTC_HOST:-rtc.${PUBLIC_BASE_URL#https://}}"
  printf 'RTC_HOST=%s\n' "$RTC_HOST"
  LIVEKIT_API_KEY="$(get_parameter_optional livekit-api-key)"
  LIVEKIT_API_SECRET="$(get_parameter_optional livekit-api-secret)"
  if [ -n "$LIVEKIT_API_KEY" ] && [ -n "$LIVEKIT_API_SECRET" ]; then
    printf 'COMPOSE_PROFILES=sala\n'
    printf 'LIVEKIT_URL=wss://%s\n' "$RTC_HOST"
    printf 'LIVEKIT_API_KEY=%s\n' "$LIVEKIT_API_KEY"
    printf 'LIVEKIT_API_SECRET=%s\n' "$LIVEKIT_API_SECRET"
  fi
  printf 'POSTGRES_DB=argos_clinical\n'
  printf 'POSTGRES_USER=argos_app\n'
  printf 'POSTGRES_PASSWORD=%s\n' "$(get_parameter postgres-password)"
  printf 'JWT_SECRET=%s\n' "$(get_parameter jwt-secret)"
  printf 'ARGOS_SECRETO_CLOUDFRONT=%s\n' "$(get_parameter_optional secreto-origen-cloudfront)"
  printf 'MAIL_USERNAME=%s\n' "$(get_parameter mail-username)"
  printf 'MAIL_PASSWORD=%s\n' "$(get_parameter mail-password)"
  printf 'MAIL_FROM=%s\n' "$(get_parameter mail-username)"
  # Transcripción en CPU de la app. El host de inferencia GPU corre la misma con otro modelo y
  # dispositivo: un cambio de estos valores va también en scripts/inferencia-actualizar.sh.
  printf 'WHISPER_MODEL=%s\n' "$(get_parameter whisper-model)"
  printf 'WHISPER_DEVICE=cpu\n'
  printf 'WHISPER_COMPUTE_TYPE=int8\n'
  printf 'WHISPER_IDIOMA=es\n'
  printf 'WHISPER_BEAM_SIZE=3\n'
  printf 'WHISPER_REFINEMENT_BEAM_SIZE=5\n'
  # Modelo del pase post-sesión (vacío = el mismo que en vivo). Ver servicio-transcripcion/app.py.
  printf 'WHISPER_REFINEMENT_MODEL=%s\n' "$(get_parameter_optional whisper-refinement-model)"
  printf 'WHISPER_REFINEMENT_CPU_THREADS=6\n'
  printf 'WHISPER_HOTWORDS=\n'
  printf 'WHISPER_MAX_REFINEMENT_AUDIO_BYTES=134217728\n'
  printf 'WHISPER_CPU_THREADS=4\n'
  printf 'WHISPER_NUM_WORKERS=2\n'
  printf 'WHISPER_MAX_CONCURRENT_INFERENCES=2\n'
  printf 'WHISPER_VAD_MIN_SILENCE_MS=250\n'
  printf 'COPILOTO_AGENTE_HABILITADO=%s\n' "$COPILOTO_HABILITADO"
  printf 'IA_PROVEEDOR=%s\n' "$IA_PROVEEDOR_VALUE"
  printf 'ARGOS_IA_SALIDA_AISLADA=%s\n' "$IA_SALIDA_AISLADA"
  printf 'ARGOS_IA_SALIDA_PROFESIONALES=%s\n' "$IA_SALIDA_PROFESIONALES"
  printf 'ARGOS_IA_AUTORIZADOR_CLAVE_PUBLICA=%s\n' "$IA_AUTORIZADOR_CLAVE_PUBLICA"
  printf 'ARGOS_IA_SALIDA_ADMITE_RAZONAMIENTO=%s\n' "$IA_SALIDA_ADMITE_RAZONAMIENTO"
  printf 'COPILOTO_MODO=%s\n' "$COPILOTO_MODO"
  printf 'COPILOTO_MODO_PROFESIONALES=%s\n' "$COPILOTO_MODO_PROFESIONALES"
  printf 'COPILOTO_EDICION_AMPLIADA=%s\n' "$COPILOTO_EDICION_AMPLIADA"
  printf 'COPILOTO_PATRONES_A_PEDIDO=%s\n' "$COPILOTO_PATRONES_A_PEDIDO"
  printf 'ARGOS_COPILOTO_ESPERASINCRONASEGUNDOS=%s\n' "$COPILOTO_ESPERA_SINCRONA"
  printf 'ANTHROPIC_MODEL=%s\n' "$MODELO_NOTA"
  printf 'ANTHROPIC_TOPICS_MODEL=%s\n' "$MODELO_TEMAS"
  printf 'PORTAL_EMAIL_INDEX_KEY=%s\n' "$PORTAL_EMAIL_INDEX_KEY"
  printf 'PORTAL_EMAIL_SOLO_INDICE=%s\n' "$PORTAL_EMAIL_SOLO_INDICE"
  printf 'ENCRYPTION_KEY=%s\n' "$(get_parameter encryption-key 2>/dev/null || true)"
  # Back Office: credenciales del primer ADMIN_PLATAFORMA. Se aplican una sola vez, cuando la
  # tabla administradores esta vacia (AdminSeedRunner). Si el parametro no existe en SSM, se
  # escribe vacio y el seed se omite con un WARN: nunca hay credenciales por defecto conocidas.
  printf 'ADMIN_SEED_EMAIL=%s\n' "$(get_parameter_optional admin-seed-email)"
  printf 'ADMIN_SEED_PASSWORD=%s\n' "$(get_parameter_optional admin-seed-password)"
  printf 'AWS_REGION=%s\n' "$REGION"
  printf 'RECORDINGS_BUCKET=argos-mvp-grabaciones-%s\n' "$ACCOUNT_ID"
  printf 'RECORDINGS_KMS_KEY_ID=alias/aws/s3\n'
  printf 'RECORDINGS_MAX_BYTES=2147483648\n'
  printf 'PROCESSING_AUDIO_ENABLED=true\n'
  printf 'PROCESSING_AUDIO_MAX_RETENTION_HOURS=2\n'
  printf 'PROCESSING_AUDIO_MAX_BYTES=134217728\n'
  # CloudFront corta a los 60 s: 3 intentos de 15 s + 1 s + 2 s de espera = 48 s en el peor caso.
  printf 'TRANSCRIPCION_REALTIME_TIMEOUT_SECONDS=15\n'
  printf 'TRANSCRIPCION_REALTIME_RETRIES=2\n'
  printf 'TRANSCRIPCION_REALTIME_BACKOFF_MS=1000\n'
  printf 'TRANSCRIPCION_REFINEMENT_TIMEOUT_MINUTES=120\n'
  printf 'EMOCIONES_REQUIRE_FACE_TRACKING=true\n'
  # ARGOS-110 (ADR-026). Sale de SSM y no de una variable de entorno porque el workflow de deploy
  # invoca este script con una lista fija de variables -solo los tags y la region-, asi que una
  # variable de entorno nunca llegaria y la bandera quedaria clavada en false.
  #
  # Encender sin tocar codigo ni workflow:
  #   aws ssm put-parameter --name /argos/mvp/diarizacion-enabled --value true --type String --overwrite
  # y volver a desplegar. Este .env se regenera entero en cada deploy, asi que editarlo a mano en la
  # instancia no sobrevive al siguiente.
  printf 'ARGOS_DIARIZACION_ENABLED=%s\n' "$DIARIZACION_ENABLED"
  printf 'ARGOS_ESPERA_ASIGNACION_HORAS=%s\n' "$ESPERA_ASIGNACION_HORAS"
  # ADR-038. Igual que la diarización: sale de SSM porque el workflow no pasa variables propias.
  #   aws ssm put-parameter --name /argos/mvp/emociones-rastreo-habilitado --value true --type String --overwrite
  printf 'ARGOS_EMOCIONES_RASTREO_HABILITADO=%s\n' "$RASTREO_HABILITADO"
  printf 'ARGOS_EMOCIONES_RASTREO_PILOTO=%s\n' "$RASTREO_PILOTO"
  # AUTOMATICA, o SIN_IDENTIDAD solo para demos con una única persona en cámara:
  #   aws ssm put-parameter --name /argos/mvp/emociones-rastreo-confirmacion --value SIN_IDENTIDAD --type String --overwrite
  printf 'ARGOS_EMOCIONES_RASTREO_CONFIRMACION=%s\n' "$RASTREO_CONFIRMACION"
  printf 'ARGOS_TOKENIZACION_PERFIL=%s\n' "$TOKENIZACION_PERFIL"
  printf 'ARGOS_TOKENIZACION_CLIENTE_COGNITO=%s\n' "$TOKENIZACION_COGNITO"
  printf 'ARGOS_TOKENIZACION_PROFESIONALES=%s\n' "$TOKENIZACION_PROFESIONALES"
  printf 'ARGOS_TOKENIZACION_INTERNA=%s\n' "$TOKENIZACION_INTERNA"
  printf 'ARGOS_TOKENIZACION_MIGRACION=%s\n' "$TOKENIZACION_MIGRACION"
  # Mercado Pago producción (ARGOS-256): credenciales de SSM y variables de pasarela
  printf 'MERCADOPAGO_ACCESS_TOKEN=%s\n' "$(get_parameter_optional mercadopago-access-token)"
  printf 'MERCADOPAGO_WEBHOOK_SECRET=%s\n' "$(get_parameter_optional mercadopago-webhook-secret)"
  printf 'MERCADOPAGO_SANDBOX=false\n'
  printf 'APP_BACKEND_BASE_URL=%s\n' "$PUBLIC_BASE_URL"
  printf 'CADDYFILE_SHA256=%s\n' "$(sha256sum Caddyfile | cut -d' ' -f1)"
  printf 'CADDYFILE_MODELOS_SHA256=%s\n' "$(sha256sum Caddyfile.modelos | cut -d' ' -f1)"
} > .env

COMPOSE_FILES=(-f docker-compose.prod.yml)

aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "$ECR_REGISTRY"

# Guard de espacio: el disco de 30 GiB ya se lleno una vez a mitad de un pull (incidente
# 2026-08-01, "no space left on device" extrayendo una capa de opencv). Mejor abortar
# temprano con un mensaje claro que dejar el compose a medio extraer.
DISPONIBLE_KB=$(df --output=avail / | tail -1)
if [ "$DISPONIBLE_KB" -lt 5242880 ]; then
  echo "Espacio en disco insuficiente para el deploy ($((DISPONIBLE_KB / 1024)) MiB libres, se requieren al menos 5120 MiB). Abortando antes del pull."
  exit 1
fi

docker compose "${COMPOSE_FILES[@]}" --env-file .env pull

# Respaldo lógico de la base: un pg_dump a S3 (backups/, se borra a los 14 días) cada 6 horas
# mientras la instancia está encendida, y uno justo antes de cada despliegue. Complementa el
# snapshot diario del disco (DLM), que corre aunque la instancia esté detenida.
# Las fotos de perfil viven en un volumen, no en la base: van en el mismo respaldo como tar.
cat > /usr/local/bin/argos-respaldo-base <<EOS
#!/usr/bin/env bash
set -euo pipefail
ENTORNO="$APP_DIR/.env"
USUARIO=\$(grep -m1 '^POSTGRES_USER=' "\$ENTORNO" | cut -d= -f2-)
BASE=\$(grep -m1 '^POSTGRES_DB=' "\$ENTORNO" | cut -d= -f2-)
docker ps --format '{{.Names}}' | grep -qx argos-postgres || { echo "argos-postgres no está corriendo"; exit 0; }
MARCA=\$(date -u +%Y%m%d-%H%M)
DESTINO="s3://argos-mvp-operacion-$ACCOUNT_ID/backups/argos-\$MARCA.dump"
docker exec argos-postgres pg_dump -U "\$USUARIO" -d "\$BASE" -Fc \\
  | aws s3 cp - "\$DESTINO" --sse AES256 --region "$REGION" --only-show-errors
echo "Respaldo subido a \$DESTINO"
if docker inspect argos-backend >/dev/null 2>&1; then
  FOTOS="s3://argos-mvp-operacion-$ACCOUNT_ID/backups/perfiles-\$MARCA.tar"
  docker cp argos-backend:/app/uploads/perfiles - \\
    | aws s3 cp - "\$FOTOS" --sse AES256 --region "$REGION" --only-show-errors
  echo "Fotos de perfil subidas a \$FOTOS"
fi
EOS
chmod 700 /usr/local/bin/argos-respaldo-base
cat > /etc/systemd/system/argos-respaldo-base.service <<'EOS'
[Unit]
Description=ARGOS: pg_dump de la base a S3
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/argos-respaldo-base
EOS
cat > /etc/systemd/system/argos-respaldo-base.timer <<'EOS'
[Unit]
Description=ARGOS: respaldo de la base cada 6 horas con la instancia encendida

[Timer]
OnBootSec=20min
OnUnitActiveSec=6h

[Install]
WantedBy=timers.target
EOS
# Vigía: Docker reinicia un contenedor solo si el proceso termina. Uno colgado (JVM sin memoria,
# Whisper trabado) queda "unhealthy" para siempre. Cada minuto se cuenta cuántos chequeos seguidos
# lleva así cada contenedor y al tercero se reinicia. Queda en `journalctl -u argos-vigia`.
cat > /usr/local/bin/argos-vigia <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
CUENTAS=/run/argos-vigia
mkdir -p "$CUENTAS"
INSALUBRES="$(docker ps --filter health=unhealthy --filter name=argos- --format '{{.Names}}')"
for archivo in "$CUENTAS"/*; do
  [ -e "$archivo" ] || continue
  grep -qx "$(basename "$archivo")" <<<"$INSALUBRES" || rm -f "$archivo"
done
for nombre in $INSALUBRES; do
  cuenta=$(( $(cat "$CUENTAS/$nombre" 2>/dev/null || echo 0) + 1 ))
  if [ "$cuenta" -lt 3 ]; then
    echo "$cuenta" > "$CUENTAS/$nombre"
    echo "$nombre unhealthy ($cuenta/3)"
    continue
  fi
  ULTIMO="$(docker inspect -f '{{with .State.Health}}{{range .Log}}{{.Output}}{{end}}{{end}}' "$nombre" | tail -c 300)"
  echo "$nombre lleva 3 chequeos seguidos unhealthy; se reinicia. Último healthcheck: $ULTIMO"
  docker restart --time 30 "$nombre" >/dev/null
  rm -f "$CUENTAS/$nombre"
done
EOS
chmod 700 /usr/local/bin/argos-vigia
cat > /etc/systemd/system/argos-vigia.service <<'EOS'
[Unit]
Description=ARGOS: reinicia contenedores unhealthy
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/argos-vigia
EOS
cat > /etc/systemd/system/argos-vigia.timer <<'EOS'
[Unit]
Description=ARGOS: vigía de contenedores cada minuto

[Timer]
OnBootSec=5min
OnUnitActiveSec=1min
AccuracySec=5s

[Install]
WantedBy=timers.target
EOS
systemctl daemon-reload
systemctl enable --now argos-respaldo-base.timer argos-vigia.timer
/usr/local/bin/argos-respaldo-base || echo "Aviso: el respaldo previo al despliegue falló; se continúa."
docker logout "$ECR_REGISTRY" >/dev/null
# Sin `down`: compose recrea solo los servicios cuya imagen o configuración cambió, así que un
# release del frontend no reinicia Postgres ni los modelos. El hash de cada Caddyfile va como label
# del gateway y del enrutador de modelos para que un cambio de ese archivo también lo recree. Si vuelve a aparecer el error
# de referencias a contenedores ya eliminados que motivó el `down`, usar --force-recreate acotado
# al servicio afectado, no el stack entero.
docker compose "${COMPOSE_FILES[@]}" --env-file .env up -d --remove-orphans
# certbot necesita el puerto 80, así que renovar el certificado de la IP detiene el gateway unos
# segundos: solo se hace si vence en menos de 3 días. Ese certificado sirve únicamente al acceso
# directo por IP (CloudFront entra por origin.<dominio>), así que un fallo no tumba el release.
CERTIFICADO_IP="$APP_DIR/certbot/live/$PUBLIC_IP/fullchain.pem"
if [ -f "$CERTIFICADO_IP" ] && openssl x509 -checkend 259200 -noout -in "$CERTIFICADO_IP" >/dev/null 2>&1; then
  echo "El certificado de la IP vence en más de 3 días; el gateway sigue sin cortes."
else
  PUBLIC_IP="$PUBLIC_IP" "$APP_DIR/refresh-ip-certificate.sh" \
    || echo "Aviso: no se pudo renovar el certificado de la IP; se continúa."
fi
docker image prune -f || true

for intento in $(seq 1 72); do
  if docker compose "${COMPOSE_FILES[@]}" --env-file .env \
    exec -T backend wget -qO- http://localhost:8080/api/health >/dev/null 2>&1; then
    docker compose "${COMPOSE_FILES[@]}" --env-file .env ps
    exit 0
  fi
  echo "Esperando healthcheck del MVP ($intento/72)..."
  sleep 10
done

docker compose "${COMPOSE_FILES[@]}" --env-file .env ps
docker compose "${COMPOSE_FILES[@]}" --env-file .env logs --tail=100
exit 1
