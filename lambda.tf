# =============================================================
# Terraform: Property Enrichment Lambda
# =============================================================
# Picks up variables already declared in glue_job.tf:
#   var.aws_region, var.db_secret_arn, var.vpc_id,
#   var.private_subnet_ids, var.rds_sg_id, var.s3_bucket
# =============================================================


# ── Package the Lambda code ───────────────────────────────────
# Zips lambda_enrichment.py into a deployment package.
# psycopg2 is supplied via a Lambda Layer (see below).

data "archive_file" "enrichment_zip" {
  type        = "zip"
  source_file = "${path.module}/lambda_enrichment.py"
  output_path = "${path.module}/.build/lambda_enrichment.zip"
}


# ── psycopg2 Lambda Layer ─────────────────────────────────────
# psycopg2 has C extensions — must be compiled for Amazon Linux 2023.
#
# Build the layer once with:
#   docker run --rm \
#     -v $(pwd)/layer:/layer \
#     public.ecr.aws/lambda/python:3.12 \
#     bash -c "pip install psycopg2-binary -t /layer/python && \
#              cd /layer && zip -r9 psycopg2-layer.zip python/"
#
# Then place psycopg2-layer.zip in this directory.

resource "aws_lambda_layer_version" "psycopg2" {
  filename            = "${path.module}/psycopg2-layer.zip"
  layer_name          = "psycopg2-py312-amazonlinux2023"
  compatible_runtimes = ["python3.12"]
  description         = "psycopg2-binary compiled for Amazon Linux 2023 / Python 3.12"

  source_code_hash = filebase64sha256("${path.module}/psycopg2-layer.zip")
}


# ── IAM Role for Lambda ───────────────────────────────────────
resource "aws_iam_role" "enrichment_lambda" {
  name = "property-enrichment-lambda-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Basic execution + VPC networking (ENI creation for VPC access)
resource "aws_iam_role_policy_attachment" "enrichment_basic" {
  role       = aws_iam_role.enrichment_lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy" "enrichment_inline" {
  name = "enrichment-lambda-inline"
  role = aws_iam_role.enrichment_lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "SecretsManager"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = [var.db_secret_arn]
      }
    ]
  })
}


# ── Security Group for Lambda ─────────────────────────────────
resource "aws_security_group" "enrichment_lambda" {
  name        = "property-enrichment-lambda-sg"
  description = "Property enrichment Lambda"
  vpc_id      = var.vpc_id

  egress {
    description = "PostgreSQL to RDS"
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    security_groups = [var.rds_sg_id]
  }

  egress {
    description = "HTTPS out — Secrets Manager + Lambda APIs"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Allow Lambda SG to reach RDS
resource "aws_security_group_rule" "rds_allow_enrichment_lambda" {
  type                     = "ingress"
  from_port                = 5432
  to_port                  = 5432
  protocol                 = "tcp"
  source_security_group_id = aws_security_group.enrichment_lambda.id
  security_group_id        = var.rds_sg_id
  description              = "Allow property enrichment Lambda"
}


# ── Lambda Function ───────────────────────────────────────────
resource "aws_lambda_function" "enrichment" {
  function_name = var.enrichment_lambda
  description   = "Barangay assignment + property_metrics refresh after OSM ingest"

  role    = aws_iam_role.enrichment_lambda.arn
  runtime = "python3.12"
  handler = "lambda_enrichment.handler"

  filename         = data.archive_file.enrichment_zip.output_path
  source_code_hash = data.archive_file.enrichment_zip.output_base64sha256

  layers  = [aws_lambda_layer_version.psycopg2.arn]
  timeout = 300    # 5 min — REFRESH MATERIALIZED VIEW CONCURRENTLY on small dataset is fast
  memory_size = 256

  vpc_config {
    subnet_ids         = var.private_subnet_ids
    security_group_ids = [aws_security_group.enrichment_lambda.id]
  }

  environment {
    variables = {
      DB_SECRET_ARN = var.db_secret_arn
    }
  }

  tags = {
    Project     = "property-location-intelligence"
    Environment = "production"
    ManagedBy   = "terraform"
  }
}


# ── CloudWatch Log Group ──────────────────────────────────────
resource "aws_cloudwatch_log_group" "enrichment" {
  name              = "/aws/lambda/${aws_lambda_function.enrichment.function_name}"
  retention_in_days = 30
}


# ── CloudWatch Alarm: Lambda errors ──────────────────────────
resource "aws_cloudwatch_metric_alarm" "enrichment_errors" {
  alarm_name          = "property-enrichment-lambda-errors"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "Errors"
  namespace           = "AWS/Lambda"
  period              = 300
  statistic           = "Sum"
  threshold           = 1
  alarm_description   = "Property enrichment Lambda has failed invocations"
  treat_missing_data  = "notBreaching"

  dimensions = {
    FunctionName = aws_lambda_function.enrichment.function_name
  }
}


# ── Outputs ───────────────────────────────────────────────────
output "enrichment_lambda_arn" {
  value = aws_lambda_function.enrichment.arn
}

output "enrichment_lambda_name" {
  value = aws_lambda_function.enrichment.function_name
}

output "psycopg2_layer_arn" {
  value = aws_lambda_layer_version.psycopg2.arn
}
