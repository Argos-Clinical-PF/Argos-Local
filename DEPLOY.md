# Deploy del MVP de ARGOS en AWS

## Arquitectura

```text
GitHub Actions (OIDC) -> ECR -> SSM -> EC2 c7i.2xlarge
Usuario -> HTTPS argosclinical.online -> CloudFront -> origin.argosclinical.online
        -> EIP -> Caddy -> Nginx frontend -> backend -> PostgreSQL
                                                 \-> emociones
                                                 \-> enrutador de modelos -> host GPU o Whisper en CPU
```

> **CloudFront está delante de todo desde el 2026-08-06.** `argosclinical.online` no resuelve al
> EC2: resuelve a CloudFront, que reenvía al origen. Un 4xx que no aparezca en los logs del backend
> probablemente lo generó CloudFront. La distribución de la cuenta actual no tiene WAF: ver
> [«AWS WAF y las rutas de subida»](#aws-waf-y-las-rutas-de-subida) más abajo y
> [ADR-023](../Argos-Documentacion/ADRs/ARGOS_ADR_023_Arquitectura_AWS_y_Dominio.md).

- No requiere ALB, SSH ni credenciales AWS guardadas en GitHub.
- `origin.argosclinical.online` es el acceso directo al origen, sin pasar por CloudFront: sirve para
  descartar al borde cuando algo falla.
- Caddy obtiene y renueva automáticamente un certificado público y acepta TLS 1.2 y 1.3.
- PostgreSQL, backend y transcripción no publican puertos al exterior.
- La instancia compute-optimized aporta 8 vCPU sostenidas para la inferencia CPU
  y permanece detenida fuera de demos.
- El despliegue automático ocurre al integrar cambios en `main`.

Esta arquitectura es para demostración del MVP y no debe procesar datos clínicos
reales hasta completar la revisión integral de privacidad y seguridad.

## Infraestructura

Desde `Argos-Local/terraform`, con un perfil de la cuenta 616322963974:

```bash
export AWS_PROFILE=argos-nuevos   # o el perfil propio de esa cuenta
terraform init
terraform workspace select cuenta-nueva
terraform plan
terraform apply
terraform output
```

Si falla con `Unable to locate credentials`, listar los perfiles disponibles con
`aws configure list-profiles`.

Terraform administra EC2/EIP, ECR, S3 operativo, SSM, IAM, CloudFront, la página de pausa, el
grupo de logs, el rol OIDC `argos-github-actions` y el host de inferencia GPU
([«Host de inferencia GPU»](#host-de-inferencia-gpu-adr-037)).

### Estado de Terraform

El estado vive en S3, en `argos-terraform-estado-616322963974` (versionado y cifrado), con bloqueo
nativo de S3 (`use_lockfile`, Terraform 1.11 o posterior): todos ven el mismo estado y dos `apply`
simultáneos no se pisan. El workspace de la cuenta es `cuenta-nueva` (clave
`env:/cuenta-nueva/argos/terraform.tfstate`). El bucket se crea a mano, fuera de este estado, para
que Terraform no administre el lugar donde se guarda a sí mismo.

Migración desde el estado local (una sola vez, desde la máquina que tiene
`terraform/terraform.tfstate.d/cuenta-nueva/`):

1. Crear el bucket:

   ```bash
   export AWS_PROFILE=argos-nuevos
   BUCKET=argos-terraform-estado-616322963974
   aws s3api create-bucket --bucket "$BUCKET" --region us-east-1
   aws s3api put-bucket-versioning --bucket "$BUCKET" \
     --versioning-configuration Status=Enabled
   aws s3api put-bucket-encryption --bucket "$BUCKET" --server-side-encryption-configuration \
     '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'
   aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
     BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
   aws s3api put-bucket-policy --bucket "$BUCKET" --policy "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"DenyInsecureTransport\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"s3:*\",\"Resource\":[\"arn:aws:s3:::$BUCKET\",\"arn:aws:s3:::$BUCKET/*\"],\"Condition\":{\"Bool\":{\"aws:SecureTransport\":\"false\"}}}]}"
   ```

2. Respaldar el estado local y sacar del medio el workspace `default`, que es de la cuenta vieja
   (915093573341) y no debe terminar en el bucket de la nueva:

   ```bash
   cd terraform
   RESPALDO=~/argos-tfstate-respaldo-$(date +%Y%m%d)
   mkdir -p "$RESPALDO"
   cp -R terraform.tfstate.d "$RESPALDO"/
   mv terraform.tfstate terraform.tfstate.*backup "$RESPALDO"/
   ```

3. Migrar (responder `yes` a copiar los workspaces a `s3`):

   ```bash
   terraform init -migrate-state
   terraform workspace select cuenta-nueva
   terraform plan    # solo los cambios pendientes del código, nunca "48 to add"
   aws s3 ls "s3://$BUCKET" --recursive
   ```

4. Con el plan correcto, sacar el estado local del repositorio para que nadie lo use por error:
   `mv terraform.tfstate.d "$RESPALDO"/terraform.tfstate.d-migrado`.

## Parámetros SSM

Los secretos se almacenan cifrados en Parameter Store bajo `/argos/mvp/`:

```text
public-base-url
origin-base-url
postgres-password
jwt-secret
encryption-key
portal-email-index-key
mail-username
mail-password
admin-seed-email
admin-seed-password
secreto-origen-cloudfront
anthropic-api-key
mercadopago-access-token
mercadopago-webhook-secret
livekit-api-key
livekit-api-secret
```

El índice de acceso al portal usa una clave propia de 32 bytes en Base64 en un `SecureString`.
Durante la etapa aditiva, la ausencia del parámetro conserva la ruta anterior. Un error de SSM
o un valor inválido cancela el despliegue antes de reemplazar el bundle.

El parámetro `/argos/mvp/portal-email-solo-indice` admite `true` o `false` (valor inicial).
Activarlo después de validar la cobertura del índice y desplegar un backend con V138. Los nuevos
registros se crean con el correo cifrado y el índice. Para volver al modo aditivo, conservar la
clave y una imagen con V138 o posterior.

Y estas banderas y modelos, con su valor en producción al 2026-10-31:

| Parámetro | Valor |
|---|---|
| `ia-proveedor` | `BEDROCK` |
| `ia-bedrock-modelo-nota` | `us.anthropic.claude-sonnet-4-6` |
| `ia-bedrock-modelo-temas` | `us.anthropic.claude-sonnet-4-6` (antes Sonnet 4.5, que pasó a Legacy y Bedrock ya no deja invocar) |
| `whisper-model` | `small` |
| `whisper-refinement-model` | `large-v3-turbo` |
| `diarizacion-enabled` | `true` |
| `emociones-rastreo-habilitado` | `true` |

El compose de producción fija `ARGOS_TEMAS_PROVIDER=CLAUDE`: los temas de cada sesión salen del modelo de `ia-bedrock-modelo-temas` por la salida aislada cuando el paciente autorizó la IA externa y la transcripción. Sin esa autorización, o si el modelo no responde, se usa el extractor local. Para volver al extractor local, cambiar ese valor a `LOCAL` en `docker-compose.prod.yml` y desplegar.

Nunca guardar estos valores en GitHub, archivos versionados ni salidas de CI.

### Credenciales de Producción de Mercado Pago

Para habilitar el cobro real de suscripciones (ARGOS-256), se configuran las credenciales productivas de la cuenta del titular obtenidas en «Tus integraciones» de Mercado Pago:

```bash
aws ssm put-parameter --region us-east-1 --name /argos/mvp/mercadopago-access-token --type SecureString --value "APP_USR-..."
aws ssm put-parameter --region us-east-1 --name /argos/mvp/mercadopago-webhook-secret --type SecureString --value "..."
```

El script `deploy-mvp.sh` inyecta automáticamente estos valores en el `.env` del backend junto con `MERCADOPAGO_SANDBOX=false` y `APP_BACKEND_BASE_URL`.


### Secreto de origen de CloudFront

El backend limita el login, la recuperación de contraseña y los reportes de error por la IP real del
visitante, que CloudFront informa en `CloudFront-Viewer-Address`. Como el origen también es alcanzable
directo por 443, ese header solo se acepta si la request trae `X-Argos-Origen` con el secreto que
agrega CloudFront; si no, se limita por la IP de la conexión.

Orden para activarlo (o rotarlo), porque un backend con el secreto y un CloudFront sin él haría que
todos los usuarios de un mismo borde compartan un único límite:

1. Crear el parámetro, solo hexadecimal para que no haya que escapar nada en el `.env`:
   `aws ssm put-parameter --profile argos-nuevos --region us-east-1 --name /argos/mvp/secreto-origen-cloudfront --type SecureString --value "$(openssl rand -hex 32)"` (para rotar, `--overwrite`).
2. `terraform plan` y `terraform apply`: la distribución se actualiza en el lugar y agrega el header al
   origen `argos-ec2-origin`. Esperar a que quede `Deployed`.
3. Recién entonces desplegar (Release MVP): `deploy-mvp.sh` escribe `ARGOS_SECRETO_CLOUDFRONT` en el `.env`.

Sin el parámetro, el deploy deja el secreto vacío y el backend confía siempre en `CloudFront-Viewer-Address`
(como antes); el `terraform plan` falla hasta crear el parámetro del paso 1.

## Automatización

Cada repositorio de servicio contiene `.github/workflows/ci-cd.yml`:

- Pull request a `develop` o `main`: valida código e imagen.
- Push a `main`: publica `main` y `sha-<commit>` en ECR, llama al workflow
  reutilizable de `Argos-Local`, despliega y vuelve a detener la EC2.

`Argos-Local` contiene:

- `Release MVP` (`deploy.yml`): workflow reutilizable por los servicios, con manifiesto y rollback.
  También corre a mano y ante cambios del Compose, los Caddyfile o el script de deploy.
- `Operate MVP` (`operate.yml`): iniciar, detener o consultar el estado de la instancia y del host GPU.

## El Compose que manda es `docker-compose.prod.yml`

El deploy sube ese archivo a S3 y la EC2 lo ejecuta contra las imágenes de ECR. **Un cambio de
configuración que solo toque `docker-compose.yml` no llega a producción.**

Los defaults de producción se resuelven en tres niveles, de menor a mayor prioridad:

1. el default `${VAR:-valor}` del propio `docker-compose.prod.yml`;
2. un `.env` en el disco de la instancia, si existe;
3. las variables que inyecta el workflow.

## FER es la única fuente emocional (ADR-027)

El encoder de audio adaptado (ADR-025) y la fusión intermedia (ADR-024) se eliminaron:
`transcripcion` vuelve a servir un solo modelo Whisper (`/transcribir`), y `emociones` solo
expone `/infer/video` — idéntico en sesiones presenciales y virtuales. Ver
[ADR-027](../Argos-Documentacion/ADRs/ARGOS_ADR_027_Eliminacion_de_la_Fusion_Tardia.md), que
deroga ambos ADRs.

## AWS WAF y las rutas de subida

**Hoy no hay WAF.** La distribución `E1NVBUHYJC6UL0` no tiene WebACL y `waf_habilitado` está en
`false`, de modo que un `403` en una subida no viene de un WAF de esta cuenta. El borde queda sin esa
protección: hay que revisarlo antes de procesar pacientes reales (ADR-023).

### Encenderlo

Un WebACL propio cuesta del orden de USD 9 por mes. Se activa con `waf_habilitado = true` en
`terraform.tfvars` y `terraform apply`. Terraform crea `argos-web-acl` con:

- una regla `Allow` para las tres rutas multipart: `/api/sessions/{id}/transcripcion`,
  `/api/sessions/{id}/analisis-emocional/video` y `/api/perfil/foto`;
- los tres grupos administrados de AWS: `AmazonIpReputationList`, `CommonRuleSet` y
  `KnownBadInputsRuleSet`;
- en `Count`, las reglas que inspeccionan el cuerpo (`SizeRestrictions_BODY` y las demás `*_BODY`).

### No crearlo desde el asistente de CloudFront

La cuenta anterior tuvo ese problema: el asistente puso `CommonRuleSet` en `Block`, y
`SizeRestrictions_BODY` rechaza con `403` todo cuerpo mayor a 8.192 bytes. Fallaban **solo** el audio,
los frames de video y la foto de perfil, sin nada en los logs del backend, y la sala mostraba
«análisis facial: modelo no disponible».

Además, ese WebACL queda atado a un **plan de precios** de CloudFront: no admite reglas propias, la
distribución no puede quitarlo ni cambiarlo, y la suscripción solo se cancela desde la consola. La
historia completa está en
[ADR-023](../Argos-Documentacion/ADRs/ARGOS_ADR_023_Arquitectura_AWS_y_Dominio.md).

### Diagnóstico si vuelve a aparecer

El tamaño del cuerpo es lo único que cambia entre las dos pruebas:

```bash
head -c 8000  /dev/zero | tr '\0' a > /tmp/chico.bin   # 8 KB  -> debe pasar
head -c 30000 /dev/zero | tr '\0' a > /tmp/grande.bin  # 30 KB -> si da 403, es un WAF
for f in chico grande; do
  printf '%s -> ' "$f"
  curl -s -o /dev/null -w '%{http_code}\n' -X POST \
    https://argosclinical.online/api/waf-probe --data-binary @/tmp/$f.bin
done
```

Un `403` solo en el grande apunta a una regla de tamaño de cuerpo.

## Agrupamiento de voces (ARGOS-110 / ADR-026)

**Encendido en producción.** El default del código es apagado. Enciende dos cosas a la vez: el
agrupamiento de voces en sesiones presenciales, y la **compuerta** que frena la nota clínica hasta que el profesional dice qué grupo
es el paciente.

La bandera **sale de SSM, no de una variable de entorno**: el workflow de deploy invoca
`deploy-mvp.sh` con una lista fija de variables —solo los tags y la región—, así que una variable
de entorno nunca llegaría. El host de inferencia GPU lee el mismo parámetro, y el mismo redeploy
lo actualiza.

```bash
aws ssm put-parameter --name /argos/mvp/diarizacion-enabled \
  --value true --type String --overwrite
# y volver a desplegar para que el .env de la instancia se regenere
```

**El `.env` de la instancia se regenera entero en cada deploy**, así que editarlo a mano no
sobrevive al siguiente.

**Orden de despliegue:** `Argos-Local` a `main` **primero** —el workflow toma el Compose y el script
de `main`, así que si va después el backend arranca sin las variables—, después transcripción
—trae el encoder WeSpeaker y, como nadie pide agrupar todavía, no cambia nada—, y por último el
backend.

**Reversión:** poner el parámetro en `false` y redesplegar. Las sesiones que quedaron esperando
confirmación se destraban solas al vencer el plazo de `ARGOS_ESPERA_ASIGNACION_HORAS` (24 h por
defecto), o antes con el botón "Continuar sin asignar".

**Qué se puede medir con esto encendido, y qué no.** El DER no: necesita el audio más una anotación
de referencia, y el audio efímero se borra apenas termina el procesamiento. Sí se pueden medir la
tasa de abstención, la cobertura, la distribución del margen contra el 0,30 adoptado, y —la más
útil— cuántos fragmentos corrige el profesional a mano después de asignar, que queda registrado en
`origen_hablante = 'PROFESIONAL'`.

## Rastreo del rostro por cuadros (ADR-038)

**Encendido en producción para todos los profesionales**, con riesgo aceptado en ADR-038. El default
del código es apagado. Encendido, la sala manda cuadros de la vista del paciente (entre 2,5 y 5 por
segundo) en vez de una foto por ventana de 4 s, el backend sigue el rostro del paciente y una
ventana solo se lee con los cuadros en los que el rastro está confirmado, continuo y sin tapar.

Igual que la diarización, la bandera **sale de SSM**:

```bash
aws ssm put-parameter --name /argos/mvp/emociones-rastreo-habilitado \
  --value true --type String --overwrite
# opcional: solo estos profesionales (UUIDs separados por coma); sin el parámetro, todos
aws ssm put-parameter --name /argos/mvp/emociones-rastreo-piloto \
  --value "<uuid>,<uuid>" --type String --overwrite
# y volver a desplegar para que el .env de la instancia se regenere
```

**Orden de despliegue:** `Argos-Local` a `main` primero, después la imagen de `emociones` (trae
`/infer/cuadro`), el backend y por último el frontend. Con la bandera apagada cada pieza nueva
convive con las viejas: un frontend sin el modo nuevo sigue con una foto por ventana, y un backend
nuevo con la bandera apagada responde como antes.

**Reversión:** poner `emociones-rastreo-habilitado` en `false` y redesplegar. La sala recibe un 404
en `/cuadros` y vuelve sola a una foto por ventana. No cambiar la bandera con sesiones en curso: una
sala que vuelve a la foto por ventana puede chocar con la numeración de una ventana que el rastreo
cerró después.

**Modo sin identidad (solo demostraciones).** Con el rastreo encendido, el parámetro opcional
`emociones-rastreo-confirmacion` elige cómo se decide quién es el paciente. Sin él vale `AUTOMATICA`,
el comportamiento de ADR-038. Con `SIN_IDENTIDAD` se siguen mandando los mismos cuadros, pero cada
uno se clasifica sobre la cara de mayor confianza del detector, sin confirmar identidad, sin purgas
y sin retener lecturas. Una sesión nunca se traba en `IDENTIDAD_SIN_CONFIRMAR`, pero **cualquier otra
cara que entre en la cámara del paciente se registra como si fuera él**. Usarlo solo con una única
persona frente a esa cámara y volver a `AUTOMATICA` después de la demostración:

```bash
aws ssm put-parameter --name /argos/mvp/emociones-rastreo-confirmacion \
  --value SIN_IDENTIDAD --type String --overwrite   # o AUTOMATICA para volver
# y volver a desplegar; rige para las sesiones que empiezan después
```

**Qué mirar.** Una línea INFO por ventana (sesión, número de ventana, cuadros recibidos y usados,
motivo de abstención, traceId); nunca cajas, firmas ni huellas. El modo de carga (`NORMAL`,
`CPU_COMPARTIDA`, `PROTECCION`) sale del `/health` del enrutador de modelos: con el host GPU
sirviendo, la transcripción no compite por la CPU de la app.

### Medición en la c7i (diseño 8.7)

Antes de encender el rastreo se mide en la c7i.2xlarge con un **stack de prueba junto a producción**:
backend y servicio de emociones de las imágenes a validar, con una base propia, la bandera encendida
y la cuenta demo del seed. Usa la transcripción real (el enrutador de modelos), así que mide la
contención de CPU de verdad; producción y sus datos no se tocan, y no hace falta ninguna contraseña
de producción. El backend de prueba escucha solo en `127.0.0.1:8081` de la instancia.

1. Imágenes amd64 con un tag de prueba en ECR (por ejemplo `prueba-<sha corto>`), desde `develop`:
   `docker build --platform linux/amd64 --target runtime` en Argos-Backend y `--target production`
   con `services/servicio-emociones/Dockerfile` en Argos-Entrenamiento.
2. Encender la EC2 (`Operate MVP`, `start`; con `gpu: false` para `CPU_COMPARTIDA`).
3. Levantar el stack de prueba por Session Manager:

   ```bash
   jq -n --rawfile s scripts/rastreo-prueba-instancia.sh --arg a "set -- arriba prueba-<backend> prueba-<emociones>" \
     '{commands: ([$a] + ($s | split("\n")))}' > /tmp/rastreo-prueba.json
   aws ssm send-command --instance-ids <instancia> --document-name AWS-RunShellScript \
     --parameters file:///tmp/rastreo-prueba.json
   aws ssm start-session --target <instancia> --document-name AWS-StartPortForwardingSession \
     --parameters '{"portNumber":["8081"],"localPortNumber":["18081"]}'
   ```

4. Carga desde la máquina local por el túnel, 10 a 20 minutos por corrida; con
   `ARGOS_CUADROS_ARCHIVO` los cuadros sintéticos se generan una vez:

   ```bash
   export ARGOS_BASE=http://localhost:18081 ARGOS_CUADROS_ARCHIVO=/tmp/cuadros.bin
   SESIONES=4 MINUTOS=15 SIN_CUADROS=1 node scripts/carga-rastreo-rostro.mjs   # referencia sin emociones
   for s in 1 2 4 8; do SESIONES=$s MINUTOS=10 node scripts/carga-rastreo-rostro.mjs; done
   ```

   En la instancia, la CPU del servicio de emociones de prueba sale de
   `docker exec argos-prueba-emociones cat /sys/fs/cgroup/cpu.stat` antes y después de cada corrida, y
   el RTF de cada fragmento de la tabla `transcripciones` de la base de prueba.
5. El modo `NORMAL` se mide con el host GPU sirviendo (`Operate MVP` con `gpu: true`; el `/health`
   del enrutador dice `"device":"cuda"`).
6. La sala en el navegador contra el stack de prueba, desde Argos-Frontend:
   `ARGOS_E2E_ROSTRO_REAL=1 ARGOS_E2E_API=http://localhost:18081 npx playwright test -c playwright.rostro-real.config.ts`
   (la API en `localhost`, no `127.0.0.1`: si no, la cookie de la sesión no viaja).
7. Bajar el stack (`set -- abajo <tags>` con el mismo script) y detener la EC2.

| Medida | Pasa si |
|---|---|
| Transcripción con rastreo, `CPU_COMPARTIDA`, S de 1 a 4 | latencia p95 de los fragmentos hasta 1,10 veces la referencia y hasta 8 s; RTF p95 hasta 0,5; ninguna falla ni bache |
| CPU de `argos-prueba-emociones` | hasta 1,5 núcleos; el frenado de cgroup se informa |
| Edad del recuadro en el navegador | p50 hasta 300 ms y p95 hasta 450 ms |
| Filas | una por ventana, numeración contigua, también bajo sobrecarga |

Si la transcripción no pasa, se bajan los presupuestos de `CPU_COMPARTIDA`
(`argos.emociones.rastreo.presupuesto.cpu-compartida`) hacia los de `PROTECCION`.

## Sala ARGOS: LiveKit en la EC2 (ADR-041, WP9)

La videollamada integrada corre como un contenedor más (`livekit`, perfil `sala` de
`docker-compose.prod.yml`). El media **no pasa por CloudFront**:

| Qué | Por dónde |
|---|---|
| Señalización (WebSocket) | `wss://rtc.<dominio>` → Caddy (443) → `livekit:7880` en la red del host |
| Media | UDP 50000-60000 directo a la Elastic IP; TCP 7881 si la red bloquea UDP |
| TURN | UDP 3478 y TLS 5349, con relay en UDP 40000-40999 |

Terraform crea el registro `rtc.<dominio>`, abre esos puertos en el security group y suma
`wss://rtc.<dominio>` a la `connect-src` de la CSP. El 7880 no se abre: solo entra por Caddy.

**Habilitarla.** Sin las claves en SSM, el perfil no se activa, el backend responde
`SALA_NO_CONFIGURADA` y los profesionales usan la videollamada externa:

```bash
aws ssm put-parameter --name /argos/mvp/livekit-api-key \
  --value "argos-$(openssl rand -hex 4)" --type SecureString --overwrite
# El backend se niega a arrancar con un secreto de menos de 32 caracteres (ValidadorSecretos).
aws ssm put-parameter --name /argos/mvp/livekit-api-secret \
  --value "$(openssl rand -hex 32)" --type SecureString --overwrite
# opcional: otro host para la señalización (por defecto rtc.<dominio de PUBLIC_BASE_URL>)
aws ssm put-parameter --name /argos/mvp/rtc-host --value "rtc.argosclinical.online" --type String --overwrite
# terraform apply (DNS, puertos, CSP) y volver a desplegar para regenerar el .env
```

**Orden de despliegue:** `terraform apply` primero (sin el DNS, Caddy no consigue el certificado de
`rtc.`), después `Argos-Local` a `main`, el backend y por último el frontend. Un frontend nuevo con la
sala deshabilitada ofrece la videollamada externa desde la preparación.

**El certificado del TURN.** LiveKit usa el que Caddy saca para `rtc.<dominio>` (volumen
`argos-caddy-data`, solo lectura) y lo lee al arrancar. En el primer despliegue el contenedor se
reinicia hasta que Caddy lo obtiene; después de una renovación hay que reiniciar `argos-livekit` (la
EC2 se apaga y prende con cada demo, así que en la práctica se recarga solo).

**Probarla.** `curl https://rtc.<dominio>` responde `OK`. La conectividad real (4G con CGNAT, Wi-Fi
hogareño y corporativo con UDP bloqueado) se registra en ARGOS-243. Si
alguna red crítica no conecta, la contingencia es LiveKit Cloud con el mismo SDK (ADR-041): cambiar
`LIVEKIT_URL`, `livekit-api-key` y `livekit-api-secret`; no se configura de antemano.

**Costo.** El contenedor usa la misma EC2, que ya está encendida durante la sesión; el tráfico de una
sesión 1:1 entra en los 100 GB mensuales gratuitos de salida.

## Operación diaria

Para una demo:

1. Verificar que no haya un workflow `Release MVP` en ejecución.
2. Ejecutar `Operate MVP` con acción `start` desde GitHub Actions o por CLI:

   ```bash
   gh workflow run operate.yml -f action=start
   gh run list --workflow operate.yml --limit 1
   ```

3. Esperar que el workflow finalice. El arranque de EC2, Docker y los modelos
   puede tardar entre cuatro y ocho minutos; `running` no significa todavía que
   la aplicación esté saludable.
4. Abrir `https://argosclinical.online` solamente después del smoke test.
5. Al terminar, ejecutar `Operate MVP` con acción `stop`. Igual que Release MVP, antes consulta
   `/api/health/deployment-safety`: con sesiones, cargas o jobs post-sesión activos, o si no puede
   confirmarlo, falla sin detener nada. Esperar a que terminen, o relanzar con `forzar=true`
   sabiendo que corta la sesión en vivo.

   ```bash
   gh workflow run operate.yml -f action=stop
   ```

La consola de EC2 también puede iniciar la instancia, pero no espera el health
de la aplicación. Los workflows de release la detienen siempre al finalizar,
incluso si el despliegue falla.

También se puede desplegar manualmente desde `Release MVP`, seleccionando los
tags deseados y si la EC2 debe detenerse después de validar.

## La EC2 se detiene sola después de cada release

El workflow reutilizable de deploy apaga la instancia al terminar, incluso cuando el despliegue
falla (salvo cuando el gate de trabajo clínico lo canceló: ahí hay alguien usándola). Es deliberado —fuera de demos la EC2 no debe quedar encendida— pero tiene un efecto que
sorprende: **cada merge a `main` deja el sitio abajo** hasta que alguien lo vuelve a levantar.

Durante un período de demo eso es justamente lo que no se quiere. La variable de repositorio
`DETENER_EC2_TRAS_DEPLOY` lo controla sin tocar el workflow.

> **Va en los repos que LLAMAN al workflow, no en `Argos-Local`.** `deploy.yml` es un workflow
> reutilizable: el contexto `vars` que ve es el del repositorio que lo invoca. Definirla sólo en
> `Argos-Local` no tiene ningún efecto sobre un deploy disparado por un merge en el backend o el
> frontend — el deploy corre igual y apaga la instancia.

```bash
# La instancia queda encendida después de cada deploy (período de demo)
for repo in Argos-Backend Argos-Frontend Argos-Local; do
  gh variable set DETENER_EC2_TRAS_DEPLOY --body false --repo "Argos-Clinical-PF/$repo"
done

# Vuelve al comportamiento de ahorro
for repo in Argos-Backend Argos-Frontend Argos-Local; do
  gh variable set DETENER_EC2_TRAS_DEPLOY --body true --repo "Argos-Clinical-PF/$repo"
done
```

Con permisos de administrador de la organización alcanza con definirla una vez a nivel org
(`gh variable set ... --org Argos-Clinical-PF --visibility all`).

Con la variable en `false` **la instancia queda corriendo y genera costo**: hay que detenerla a
mano al terminar, con `Operate MVP` acción `stop`. Antes y después de cada jornada de demo,
confirmar el estado de la instancia.

## Costos

Con la EC2 detenida se mantienen únicamente EBS, EIP, ECR, S3 de bajo uso y el dominio. No hay
costo fijo de ALB. CloudFront no tiene cargo fijo pero sí por request y transferencia, ambos
despreciables al volumen actual. Antes y después de cada demo, confirmar que la instancia
`argos-app` esté en estado `stopped` y el host de inferencia GPU en `desired 0` (`Operate MVP`
con `status`).

## Cómo se aplica un release

`deploy-mvp.sh` corre en la instancia por SSM y hace, en orden:

1. **Gate de trabajo clínico.** Si `argos-backend` está corriendo, consulta
   `/api/health/deployment-safety` (sesiones `EN_CURSO` o `FINALIZANDO`, jobs post-sesión, audios
   y cargas pendientes). Si no es seguro, sale con código 75 sin tocar nada: el run falla con
   «Deploy cancelado», no revierte y no apaga la instancia. Reintentar cuando termine, o relanzar
   `Release MVP` a mano con `forzar=true` sabiendo que corta la sesión en vivo. Si el backend no
   responde, no hay sesión que proteger y sigue. Si el workflow tuvo que encender la EC2, el gate se
   omite: recién encendida no puede haber una sesión en vivo. Una sesión que quedó `EN_CURSO`
   porque nadie la finalizó también bloquea: finalizarla desde la app o usar `forzar=true`.
2. **Configuración de IA.** Lee de SSM `ia-proveedor`, `ia-bedrock-modelo-nota` e
   `ia-bedrock-modelo-temas`. Si alguno no se puede leer, si el proveedor no es `BEDROCK` o si un
   modelo no es un perfil de inferencia `us.`, sale con código 78 sin tocar nada: el run falla con
   «Deploy cancelado» y no revierte. Corregir el parámetro y relanzar.
3. Copia el bundle, que el workflow dejó en `/home/ec2-user/argos/entrante/`, a la carpeta de la
   app: un deploy cancelado no deja un `Caddyfile` ni un compose sin desplegar junto al `.env`
   viejo. Regenera el `.env`, baja las imágenes, toma un respaldo (dump y fotos) e instala los
   timers.
4. `docker compose up -d --remove-orphans`, sin `down`: solo se recrean los servicios cuya imagen o
   configuración cambió, así que un release del frontend reinicia solo nginx y no Postgres ni los
   modelos. El hash del `Caddyfile` va como label del gateway para que un cambio de ese archivo
   también lo recree.
5. Renueva el certificado de la IP solo si vence en menos de 3 días (certbot detiene el gateway
   unos segundos).

### Rollback automático

Si el comando de deploy o el smoke test fallan, el workflow vuelve solo al último manifiesto
promovido (`deploy/manifests/current.json`, que no cambió) con el bundle de ese release, repite el
smoke test y el run termina igual en rojo. El resumen del run dice a qué release volvió. No revierte
cuando el gate canceló el deploy (no cambió nada), cuando la configuración de IA no es válida (el
script del release anterior la aceptaría con la API pública), cuando la acción era un `rollback` manual, ni
cuando el comando SSM seguía corriendo. Los bundles de `deploy/releases/` se borran a los 365
días; los manifiestos no se borran. Si el bundle del último release promovido ya no existe, el run
lo avisa: relanzar `Release MVP` con `action: deploy` y `service: bundle`, que toma los tags de
`current.json` con el bundle de main.

## Logs

Los contenedores escriben en CloudWatch Logs, grupo `/argos/mvp`, un stream por contenedor
(`argos-backend`, `argos-frontend`, ...), con 14 días de retención. Sobreviven a los deploys y al
apagado. `docker logs` sigue funcionando en la instancia, pero solo desde la última vez que se
recreó el contenedor. El driver está en modo `non-blocking`: si CloudWatch no responde se descartan
líneas, la aplicación no se frena.

```bash
aws logs tail /argos/mvp --log-stream-names argos-backend --since 2h --follow
```

p95 de la API en CloudWatch Logs Insights (grupo `/argos/mvp`), sobre el formato `argos` de nginx:

```text
filter @logStream = "argos-frontend" and @message like /"(GET|POST|PUT|PATCH|DELETE) \/api\//
| parse @message "rt=* urt=*" as rt, urt
| stats pct(rt, 95) as p95_total, pct(urt, 95) as p95_backend, count(*) as pedidos by bin(1h)
```

## Vigía de contenedores

Docker reinicia un contenedor solo cuando su proceso termina: uno colgado (JVM sin memoria, Whisper
trabado) queda `unhealthy` indefinidamente. `deploy-mvp.sh` instala `argos-vigia.timer`, que cada
minuto cuenta los chequeos seguidos en que cada contenedor `argos-*` figura `unhealthy` y al tercero
lo reinicia, dejando el último resultado del healthcheck en el journal:

```bash
journalctl -u argos-vigia --since today
```

No manda alertas por mail ni SNS (decisión de costo) y no corre con la instancia detenida.

## Con la instancia detenida: página de pausa

CloudFront intenta la EC2 una sola vez, con 5 s para conectar. Si no conecta, o contesta 500, 502,
503 o 504, las navegaciones (GET, HEAD) reciben «ARGOS está en pausa» desde el bucket
`argos-mvp-pausa-616322963974`. La fuente es `terraform/pausa/index.html` y se publica con
`terraform apply`. La misma página aparece los segundos en que un deploy recrea el frontend.

- `/api/*` y `/public/*` van directo a la EC2, sin caché ni failover: con la instancia detenida
  responden el 504 de CloudFront en unos 5 s, y los 502, 504 y 404 del backend llegan tal cual.
- `/assets/*` se cachea en el borde (Managed-CachingOptimized): los nombres llevan hash y nginx los
  marca `immutable`. El HTML no se cachea, así que un deploy se ve enseguida.
- La página responde 200 en `/` y 404 en cualquier otra ruta (es el documento de error del sitio
  S3). El navegador la muestra igual.
- El bucket es público a propósito, porque el endpoint de sitio web de S3 no admite acceso privado
  desde CloudFront. No guardar ahí nada más que esa página. CloudFront le habla por HTTP (ese
  endpoint no tiene HTTPS), así que las navegaciones no reenvían cookies ni query string a ningún
  origen. El path sí viaja. Los links de consentimiento nuevos llevan el token en el fragmento
  (`/consentimiento#t=...`), que el navegador nunca envía, pero los links de revocación emitidos
  antes de ese cambio no vencen y lo llevan en el path (`/consentimiento/revocar/:token`): en un
  failover llegan por HTTP al bucket. Por eso nunca activar el registro de accesos del servidor
  (server access logging) en `argos-mvp-pausa-616322963974`: guardaría esos tokens. El nginx del
  frontend enmascara el token de esas rutas y de `/public/consents/` en su registro de acceso.

Verificación con la instancia detenida (se espera `200` y `504`, ambos en unos 5 s):

```bash
curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' https://argosclinical.online/
curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' https://argosclinical.online/api/health
```

## Timeouts: lo síncrono responde antes de los 60 s de CloudFront

CloudFront corta cada pedido al origen a los 60 s (`origin_read_timeout`; subirlo requiere pedir a
AWS un aumento de cuota). Pasado ese tiempo el navegador recibe el 504 de CloudFront aunque el
backend siga trabajando, y el reintento duplica el trabajo: otra transcripción o otra llamada a
Bedrock que se cobra.

| Camino | Peor caso | Dónde se configura |
|---|---|---|
| Fragmento de transcripción en vivo | 3 intentos de 15 s + 1 s + 2 s de espera = 48 s | `TRANSCRIPCION_REALTIME_TIMEOUT_SECONDS=15` y `TRANSCRIPCION_REALTIME_RETRIES=2` en `deploy-mvp.sh` y `docker-compose.prod.yml` |
| Cuadro de análisis emocional | 5 s | `EMOCIONES_TIMEOUT_MS` en `docker-compose.prod.yml` |
| Envío del fragmento desde el navegador | espera 100 s | `GrabacionSesion.tsx` (frontend); el backend ya responde antes de 60 s |
| Nota clínica y asistente | hasta 2 llamadas de 90 s (nota) o 60 s (asistente) | fijo en `ClienteClaudeIA` (backend); la regeneración pasa a segundo plano en otro cambio |
| Proxy `/api/` de nginx | 180 s | `nginx.conf` del frontend; no limita, CloudFront corta antes |
| Enrutador de modelos | sin límite | `Caddyfile.modelos`; los tiempos los pone el backend |

## Respaldos y recuperación

| Respaldo | Cuándo | Retención | Qué tiene |
|---|---|---|---|
| Snapshot del disco (DLM, etiqueta `Proyecto=argos`) | todos los días 07:00 UTC, aun con la instancia detenida | 7 snapshots | todo el disco: base, fotos, certificados, `.env` |
| `s3://argos-mvp-operacion-616322963974/backups/argos-<fecha>.dump` | cada 6 h con la instancia encendida y antes de cada deploy | 14 días | la base (`pg_dump -Fc`) |
| `.../backups/perfiles-<fecha>.tar` | junto con cada dump | 14 días | las fotos de perfil (volumen `argos-profile-uploads`) |

Lo escrito entre el último dump y el apagado solo queda en el snapshot del día siguiente. Las
grabaciones viven en su propio bucket y no dependen de la instancia. Transcripciones y notas están
cifradas con el parámetro `/argos/mvp/encryption-key`: un dump solo se lee con la misma clave, así
que no rotarla ni borrarla antes de restaurar. Las imágenes conservan tags inmutables `sha-*`.

Elegir el respaldo más nuevo:

```bash
export AWS_PROFILE=argos-nuevos
aws s3 ls s3://argos-mvp-operacion-616322963974/backups/ | sort | tail -4
aws ec2 describe-snapshots --owner-ids self --filters Name=tag:Proyecto,Values=argos \
  --query 'reverse(sort_by(Snapshots,&StartTime))[:3].[SnapshotId,StartTime,State]' --output table
INSTANCIA=$(aws ec2 describe-instances --filters Name=tag:Name,Values=argos-app \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
```

### A. Datos dañados, la instancia existe: volver a un snapshot

Reemplaza el disco raíz sin cambiar la instancia, la IP ni el rol. Requiere la instancia encendida
y se reinicia sola; se pierde lo escrito después del snapshot.

1. `aws ec2 start-instances --instance-ids "$INSTANCIA" && aws ec2 wait instance-running --instance-ids "$INSTANCIA"`
2. `aws ec2 create-replace-root-volume-task --instance-id "$INSTANCIA" --snapshot-id snap-...`
3. Esperar `succeeded` en
   `aws ec2 describe-replace-root-volume-tasks --filters Name=instance-id,Values="$INSTANCIA"`.
4. Verificar que el disco nuevo tenga las etiquetas de las que depende el snapshot diario, y
   ponerlas si faltan:

   ```bash
   VOLUMEN=$(aws ec2 describe-instances --instance-ids "$INSTANCIA" \
     --query 'Reservations[0].Instances[0].BlockDeviceMappings[0].Ebs.VolumeId' --output text)
   aws ec2 describe-tags --filters Name=resource-id,Values="$VOLUMEN"
   aws ec2 create-tags --resources "$VOLUMEN" \
     --tags Key=Respaldo,Value=argos-diario Key=Name,Value=argos-app-raiz
   ```

5. Correr `Operate MVP` con `start`: renueva el certificado de la IP y espera la salud.
6. Con todo verificado, borrar el volumen anterior (queda desasociado y se sigue cobrando).

### B. La instancia se perdió: instancia nueva y dump

Anotar ahora la marca `<fecha>` del dump y del tar de fotos a restaurar: unos 20 minutos después de
encender la instancia nueva, `argos-respaldo-base` sube un dump de la base vacía y un tar vacío que
pasan a ser los más nuevos de `backups/`.

1. Recrear la instancia. Conserva la IP elástica, el rol y las etiquetas del disco:
   `cd terraform && terraform workspace select cuenta-nueva && terraform apply -replace aws_instance.app`
2. Correr `Release MVP` a mano (`action: deploy`, `service: bundle`, `stop_after: false`). Instala el
   stack con una base vacía.
3. Restaurar la base desde el dump anotado, con el backend en la misma versión que tenía al
   tomarlo (si el backend actual trae migraciones posteriores, `pg_restore --clean` deja tablas de
   más y Flyway falla al recrearlas: en ese caso vaciar antes el esquema con el backend detenido,
   `DROP SCHEMA public CASCADE; CREATE SCHEMA public;`):

   ```bash
   aws s3 cp s3://argos-mvp-operacion-616322963974/backups/argos-<fecha>.dump ./restaurar.dump
   ./scripts/restaurar-respaldo.sh ./restaurar.dump argos-nuevos
   rm ./restaurar.dump   # es una copia de historias clínicas
   ```

4. Restaurar las fotos de perfil del mismo momento que el dump:

   ```bash
   aws ssm send-command --instance-ids "$INSTANCIA" --document-name AWS-RunShellScript \
     --parameters 'commands=["aws s3 cp s3://argos-mvp-operacion-616322963974/backups/perfiles-<fecha>.tar - | docker cp -a - argos-backend:/app/uploads/"]'
   ```

5. Verificar ingresando a la app (un paciente, una nota, una foto) y detener la instancia.

Todavía no se hizo un simulacro cronometrado: la primera vez, anotar acá cuánto tardó cada camino.

## Host de inferencia GPU (ADR-037)

La transcripción con GPU corre en una instancia aparte y sin estado, no en la de la app. El
2026-09-29 pasar la app a g6.2xlarge falló durante 27 minutos por falta de capacidad en us-east-1a,
y la app no puede salir de esa zona porque su disco tiene la base. La app sigue en c7i.2xlarge y un
ASG (`argos-inferencia`, mínimo 0, máximo 1) lanza el host GPU en cualquier zona con capacidad,
probando en orden g6.xlarge, g5.xlarge, g6.2xlarge y g4dn.xlarge.

```text
backend -> enrutador-modelos (Caddy :9100, interno, Caddyfile.modelos)
             1.º inferencia.argos.internal:9000   host GPU en cuda: large-v3-turbo en vivo, large-v3 en el refinamiento
             2.º transcripcion:9000               CPU de la app, igual que antes
```

- **Cómo elige el enrutador.** Consulta el `/health` de los dos cada 5 s y manda cada pedido al host
  GPU mientras responda `"estado":"ok"`. Si no (sin capacidad, arrancando, cargando el modelo,
  apagado o caído), a la CPU de la app. Cuando el host desaparece, los pedidos que lo encuentran o
  que estaban en curso en él vuelven 502 (a los 3 s si el registro DNS quedó apuntando a una IP sin
  host), y el host queda afuera 30 s aunque vuelva antes. El backend reintenta los fragmentos en vivo
  (ese reintento y los siguientes van a la CPU), pero no el refinamiento post-sesión: la grabación
  queda en ERROR y la sesión sigue con la transcripción en vivo y, si era presencial con diarización,
  sin agrupamiento de voces. El enrutador no corta pedidos largos: un refinamiento tarda lo que
  necesite.
- **Qué guarda.** Nada. El audio se procesa en memoria, el disco (cifrado con la clave `aws/ebs`,
  como el de la app) se borra al terminar la instancia y los datos clínicos siguen solo en la app. El
  tráfico entre la app y el host no sale de la VPC y va entre instancias Nitro, que lo cifran solas.
- **La GPU no factura sola más de 10 minutos.** Un vigía en el host (`argos-inferencia-vigia.timer`,
  cada 5 minutos) baja el ASG a 0 si ve la app sin correr en dos lecturas seguidas de la API. Una
  lectura fallida no cuenta: un error de la API nunca apaga el host.

### Puesta en marcha (una vez)

1. Quitar `demo_gpu` y `gpu_instance_type` del `terraform.tfvars` local: esas variables ya no
   existen. Después, `terraform apply` (workspace `cuenta-nueva`): crea la zona privada
   `argos.internal`, el grupo de seguridad, el rol, la plantilla de lanzamiento y el ASG en 0, y suma
   al rol de GitHub Actions los permisos para encenderlo y apagarlo. No cuesta nada hasta encenderlo.
   Va primero para que los workflows ya tengan esos permisos cuando llegue el paso 2.
2. `Argos-Local` a `main`: despliega el enrutador. Con el ASG en 0 todo corre en CPU como antes.
3. Para cada tag de transcripción tiene que existir en ECR la variante `argos-transcripcion:<tag>-gpu`,
   que publica la CI de Argos-Entrenamiento junto con la de CPU.

### Operación

```bash
gh workflow run operate.yml -f action=start              # app y host GPU
gh workflow run operate.yml -f action=start -f gpu=false # solo CPU
gh workflow run operate.yml -f action=status             # tipo, zona y salud vista desde el enrutador
gh workflow run operate.yml -f action=stop               # sin trabajo clínico activo: detiene la app y baja el ASG a 0
```

`start` pide el host antes de arrancar la app y espera hasta 10 minutos a que quede en servicio. Si no
hay capacidad GPU en ninguna zona, el run termina en verde con un aviso y la transcripción sigue en
CPU; el ASG sigue intentando solo. El host tarda unos minutos más en cargar el modelo, y hasta que su
`/health` responda `ok` el enrutador usa la CPU.

Para forzar CPU con la app encendida (por ejemplo, para comparar), bajar el host a mano. Nunca con
un refinamiento post-sesión en curso: el que esté corriendo en el host se pierde (los fragmentos en
vivo, en cambio, se reintentan contra la CPU). Lo más simple es bajarlo antes de empezar la sesión,
después de confirmar `"seguro":true` con la misma consulta que usa Release MVP
(`docker exec argos-backend wget -qO- http://localhost:8080/api/health/deployment-safety`, por SSM
en `argos-app`):

```bash
aws autoscaling set-desired-capacity --auto-scaling-group-name argos-inferencia --desired-capacity 0
```

### Deploys

`Release MVP` despliega la app como siempre. Si el servicio es `bundle` o `entrenamiento` (o es un
rollback) y el host GPU está en servicio, corre en él por SSM `/usr/local/bin/argos-inferencia-actualizar`:
relee el manifiesto recién promovido y recrea el contenedor solo si cambió la imagen de transcripción
o el parámetro `/argos/mvp/diarizacion-enabled`. Si la variante `-gpu` del tag nuevo no existe, saca
la versión anterior para no mezclar versiones, el enrutador usa la CPU y el run solo avisa. Un host
nuevo toma el manifiesto vigente al arrancar. Cuando Release MVP detiene la app al terminar, también
baja el ASG a 0; si eso falla, el vigía baja el host entre 5 y 10 minutos después.

Los valores del servicio de transcripción del host GPU están en `scripts/inferencia-actualizar.sh`, no
en el `.env` de la app: un cambio de esos valores en `deploy-mvp.sh` va también ahí. El user data
(`scripts/inferencia-arranque.sh`, que incluye ese script) llega a las instancias nuevas después de un
`terraform apply`.

### Modelos

El host usa large-v3-turbo en vivo (unos 1,6 GB) y large-v3 completo en el refinamiento post-sesión
(unos 3,1 GB). Medido en la GPU sobre FLEURS es_419 (80 audios, 15 minutos, 2026-09-29):

| Modelo | Errores, limpio | Errores, con ruido | Tiempo / duración del audio |
|---|---|---|---|
| large-v3-turbo | 2,94 % | 3,16 % | 0,023 |
| large-v3 | 2,52 % | 2,78 % | 0,05 |

Arranca con los dos desde `s3://argos-mvp-operacion-616322963974/modelos/huggingface/`. Si falta
alguno lo baja de Hugging Face y, ya en disco, lo sube a ese prefijo: los siguientes arranques no
dependen de Hugging Face. Para forzar una descarga nueva, borrar ese prefijo. El encoder de
voces y el VAD vienen dentro de la imagen.

### Logs

```bash
# El contenedor del host GPU
aws logs tail /argos/mvp --log-stream-name-prefix inferencia/ --since 2h --follow

# El arranque, el vigía y la GPU, por Session Manager
INSTANCIA=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names argos-inferencia \
  --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)
aws ssm start-session --target "$INSTANCIA"
#   sudo tail -100 /var/log/argos-inferencia.log
#   journalctl -u argos-inferencia-vigia --since today
#   nvidia-smi
```

### Costo

Mientras corre, además de la c7i.2xlarge (0,357 USD/h): g6.xlarge 0,805 USD/h, g5.xlarge 1,006,
g6.2xlarge 0,978 o g4dn.xlarge 0,526 (on-demand en us-east-1, septiembre de 2026), más su disco, que
se borra con la instancia. Con el ASG en 0 quedan solo la zona privada (0,50 USD por mes) y los
modelos en S3.


### Copiloto orquestado (ADR-045)

La síntesis nueva se activa con `/argos/mvp/copiloto-agente-habilitado=true` después de la aceptación local y del frontend compatible. Si falta el parámetro o no puede leerse, el despliegue deja esa síntesis apagada; ayuda, agenda y datos operativos siguen funcionando. `false` permite desactivarla en el siguiente deploy sin cambiar el modelo ni los permisos. No editar `.env` a mano: se regenera.

El script exige el perfil `us.anthropic.claude-sonnet-4-6` para la nota y para los temas, coherente con la lista IAM de Terraform. Con el mismo modelo en los dos perfiles, el backend elige el perfil de la salida aislada por el propósito de la llamada. Un cambio de modelo requiere revisar ambos lugares y los destinos del perfil. No hay fallback a la API pública.

El modo del Copiloto sale de `/argos/mvp/copiloto-modo` (`CLASICO` sin el parámetro, o `RAZONAMIENTO`, ADR-047) y de `/argos/mvp/copiloto-modo-profesionales` (UUIDs separados por coma o `todos`; sin el parámetro, todos). Con la salida aislada, `RAZONAMIENTO` exige además `/argos/mvp/ia-salida-admite-razonamiento=true`, que se carga recién después de aplicar `terraform/salida-ia` con la Lambda que acepta los bloques de pensamiento y hasta 16.000 tokens de respuesta. Completan la configuración `/argos/mvp/copiloto-edicion-ampliada` y `/argos/mvp/copiloto-patrones-a-pedido` (`true` o `false`; `false` sin el parámetro) y `/argos/mvp/copiloto-espera-sincrona-segundos` (de 1 a 60; 20 sin el parámetro). Un valor inválido o un error de lectura cancela el despliegue antes de reemplazar el bundle. Para volver atrás: `copiloto-modo=CLASICO` y un deploy del bundle.

La preparación local de noviembre incluyó un plan dirigido a `aws_iam_role_policy.ec2_bedrock`: 0 altas, 1 actualización, 0 bajas. No se aplicó. En la promoción se debe regenerar/revisar el plan, aplicar con autorización y probar la invocación con el rol de EC2; el piloto con credenciales personales no sustituye esa comprobación. No aplicar el resto de un plan con drift para entregar este permiso.
