# Monitoreo del Copiloto (Argos-Documentacion/security/ARGOS_Plan_Seguridad_Copiloto.md §8, P1-7).
# Las métricas salen de los logs del backend en /argos/mvp. Los eventos no llevan texto clínico ni
# identificadores, solo códigos:
#   error_ia codigo=<IA_*|COPILOTO_*> estado=<http>       (CFGGlobalExceptionHandler)
#   copiloto_resultado estado=... abstencion=... motivo=... (ServicioTurnosCopiloto)
#   ia_saturada motivo=LIMITE_LOCAL_DE_LLAMADAS_SIMULTANEAS (ClienteClaudeIA)
# Los umbrales son los propuestos en §6/§8; ajustarlos tras una semana de línea base.

locals {
  espacio_metricas_copiloto = "ARGOS/Copiloto"

  metricas_copiloto = {
    IaLimite              = "\"error_ia\" \"codigo=IA_LIMITE\""
    IaRechazo             = "\"error_ia\" \"codigo=IA_RECHAZO\""
    IaDatosIdentificables = "\"error_ia\" \"codigo=IA_DATOS_IDENTIFICABLES\""
    LimitePorMinuto       = "\"copiloto_resultado\" \"COPILOTO_LIMITE_POR_MINUTO\""
    IaSaturada            = "\"ia_saturada\""
    TurnoCompletado       = "\"copiloto_resultado\" \"estado=COMPLETADO\""
    TurnoAbstencion       = "\"copiloto_resultado\" \"abstencion=true\""
    TurnoFallido          = "\"copiloto_resultado\" \"motivo=FALLA\""
    RespaldoNoVerificado  = "\"copiloto_resultado\" \"motivo=RESPALDO_NO_VERIFICADO\""
    ContratoInvalido      = "\"copiloto_resultado\" \"motivo=CONTRATO_INVALIDO\""
    RechazoDelModelo      = "\"copiloto_resultado\" \"motivo=RECHAZO_DEL_MODELO\""
  }

  # nombre = [métrica, umbral (cantidad en el período), período en segundos, descripción]
  alarmas_copiloto = {
    ia-limite                  = ["IaLimite", 5, 300, "El proveedor de IA rechazó por límite de tasa 5 o más veces en 5 minutos (P0-2)."]
    ia-rechazo                 = ["IaRechazo", 3, 300, "El proveedor rechazó 3 o más pedidos en 5 minutos: revisar prompts y modelo."]
    ia-datos-identificables    = ["IaDatosIdentificables", 1, 300, "La salida aislada frenó un texto con identificadores: revisar el anonimizador."]
    copiloto-limite-por-minuto = ["LimitePorMinuto", 20, 300, "Muchos 429 por límite por minuto: posible uso automatizado de una cuenta."]
    ia-saturada                = ["IaSaturada", 5, 300, "El backend agotó su tope de llamadas simultáneas a la IA: subir la cuota o el tope."]
    copiloto-fallas            = ["TurnoFallido", 5, 900, "5 o más turnos del Copiloto fallaron en 15 minutos."]
  }
}

resource "aws_sns_topic" "alarmas_copiloto" {
  name = "argos-alarmas-copiloto"
}

resource "aws_sns_topic_subscription" "alarmas_copiloto_email" {
  topic_arn = aws_sns_topic.alarmas_copiloto.arn
  protocol  = "email"
  endpoint  = var.budget_email
}

resource "aws_cloudwatch_log_metric_filter" "copiloto" {
  for_each       = local.metricas_copiloto
  name           = "argos-copiloto-${each.key}"
  log_group_name = aws_cloudwatch_log_group.mvp.name
  pattern        = each.value

  metric_transformation {
    name          = each.key
    namespace     = local.espacio_metricas_copiloto
    value         = "1"
    default_value = "0"
  }
}

resource "aws_cloudwatch_metric_alarm" "copiloto" {
  for_each            = local.alarmas_copiloto
  alarm_name          = "argos-${each.key}"
  alarm_description   = each.value[3]
  namespace           = local.espacio_metricas_copiloto
  metric_name         = each.value[0]
  statistic           = "Sum"
  period              = each.value[2]
  evaluation_periods  = 1
  threshold           = each.value[1]
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarmas_copiloto.arn]
  ok_actions          = [aws_sns_topic.alarmas_copiloto.arn]

  depends_on = [aws_cloudwatch_log_metric_filter.copiloto]
}

# Tasa de abstención: se grafica, sin alarma hasta medir la línea base (§6: línea base + 15 puntos).
resource "aws_cloudwatch_dashboard" "copiloto" {
  dashboard_name = "argos-copiloto"
  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "metric"
        width  = 12
        height = 6
        properties = {
          title  = "Turnos del Copiloto"
          region = var.region
          stat   = "Sum"
          period = 3600
          metrics = [
            [local.espacio_metricas_copiloto, "TurnoCompletado"],
            [local.espacio_metricas_copiloto, "TurnoAbstencion"],
            [local.espacio_metricas_copiloto, "TurnoFallido"],
            [local.espacio_metricas_copiloto, "RespaldoNoVerificado"],
            [local.espacio_metricas_copiloto, "ContratoInvalido"],
            [local.espacio_metricas_copiloto, "RechazoDelModelo"],
          ]
        }
      },
      {
        type   = "metric"
        width  = 12
        height = 6
        properties = {
          title  = "Límites y rechazos de IA"
          region = var.region
          stat   = "Sum"
          period = 300
          metrics = [
            [local.espacio_metricas_copiloto, "IaLimite"],
            [local.espacio_metricas_copiloto, "IaSaturada"],
            [local.espacio_metricas_copiloto, "LimitePorMinuto"],
            [local.espacio_metricas_copiloto, "IaRechazo"],
            [local.espacio_metricas_copiloto, "IaDatosIdentificables"],
          ]
        }
      },
    ]
  })
}
