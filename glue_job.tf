# =============================================================
# Terraform: OSM Amenity Ingest Glue Job
# =============================================================
# Prerequisites already in your account:
#   - RDS PostgreSQL + PostGIS (existing)
#   - VPC + private subnets (Glue must reach RDS)
#   - S3 bucket for scripts + PBF staging
#   - Secrets Manager secret for RDS credentials
# =============================================================

terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.0" }
  }
}

# ── Variables ─────────────────────────────────────────────────
variable "aws_region"          { default = "ap-southeast-1" }
variable "db_secret_arn"       { description = "Secrets Manager ARN for RDS credentials" }
variable "s3_bucket"           { description = "S3 bucket for Glue scripts and PBF staging" }
variable "enrichment_lambda"   { description = "Name of the property enrichment Lambda function" }
variable "vpc_id"              { description = "VPC containing RDS" }
variable "private_subnet_ids"  { type = list(string) }
variable "rds_sg_id"           { description = "Security group ID of the RDS instance" }


# ── Upload Glue script to S3 ──────────────────────────────────
resource "aws_s3_object" "glue_script" {
  bucket = var.s3_bucket
  key    = "glue-scripts/glue_osm_ingest.py"
  source = "${path.module}/glue_osm_ingest.py"
  etag   = filemd5("${path.module}/glue_osm_ingest.py")
}


# ── IAM Role for Glue ─────────────────────────────────────────
resource "aws_iam_role" "glue_osm" {
  name = "glue-osm-ingest-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "glue.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "glue_service" {
  role       = aws_iam_role.glue_osm.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSGlueServiceRole"
}

resource "aws_iam_role_policy" "glue_osm_inline" {
  name = "glue-osm-inline"
  role = aws_iam_role.glue_osm.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "S3Access"
        Effect = "Allow"
        Action = [
          "s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"
        ]
        Resource = [
          "arn:aws:s3:::${var.s3_bucket}",
          "arn:aws:s3:::${var.s3_bucket}/*"
        ]
      },
      {
        Sid    = "SecretsManager"
        Effect = "Allow"
        Action = ["secretsmanager:GetSecretValue"]
        Resource = [var.db_secret_arn]
      },
      {
        Sid    = "InvokeLambda"
        Effect = "Allow"
        Action = ["lambda:InvokeFunction"]
        Resource = [
          "arn:aws:lambda:${var.aws_region}:*:function:${var.enrichment_lambda}"
        ]
      },
      {
        Sid    = "Logging"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"
        ]
        Resource = "arn:aws:logs:*:*:*"
      }
    ]
  })
}


# ── Security Group for Glue ────────────────────────────────────
# Glue needs a SG to connect to RDS inside the VPC
resource "aws_security_group" "glue_osm" {
  name        = "glue-osm-ingest-sg"
  description = "Glue OSM ingest job"
  vpc_id      = var.vpc_id

  egress {
    description = "HTTPS out (Geofabrik download + AWS APIs)"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description     = "PostgreSQL to RDS"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [var.rds_sg_id]
  }

  # Self-referencing rule required by Glue for internal task comms
  egress {
    from_port = 0
    to_port   = 65535
    protocol  = "tcp"
    self      = true
  }

  ingress {
    from_port = 0
    to_port   = 65535
    protocol  = "tcp"
    self      = true
  }
}

# Allow Glue SG to reach RDS
resource "aws_security_group_rule" "rds_allow_glue" {
  type                     = "ingress"
  from_port                = 5432
  to_port                  = 5432
  protocol                 = "tcp"
  source_security_group_id = aws_security_group.glue_osm.id
  security_group_id        = var.rds_sg_id
  description              = "Allow Glue OSM ingest job"
}


# ── Glue Network Connection (VPC) ─────────────────────────────
resource "aws_glue_connection" "rds_vpc" {
  name            = "osm-rds-vpc-connection"
  connection_type = "NETWORK"

  physical_connection_requirements {
    availability_zone      = "${var.aws_region}a"
    security_group_id_list = [aws_security_group.glue_osm.id]
    subnet_id              = var.private_subnet_ids[0]
  }
}


# ── Glue Job ──────────────────────────────────────────────────
resource "aws_glue_job" "osm_ingest" {
  name     = "osm-philippines-amenity-ingest"
  role_arn = aws_iam_role.glue_osm.arn

  command {
    name            = "pythonshell"
    python_version  = "3.9"
    script_location = "s3://${var.s3_bucket}/glue-scripts/glue_osm_ingest.py"
  }

  connections = [aws_glue_connection.rds_vpc.name]

  default_arguments = {
    "--OSM_PBF_URL"         = "https://download.geofabrik.de/asia/philippines-latest.osm.pbf"
    "--DB_SECRET_ARN"       = var.db_secret_arn
    "--ENRICHMENT_LAMBDA"   = var.enrichment_lambda
    "--S3_STAGING_BUCKET"   = var.s3_bucket
    "--AWS_REGION"          = var.aws_region
    "--job-language"        = "python"
    "--TempDir"             = "s3://${var.s3_bucket}/glue-tmp/"
    "--enable-job-insights" = "true"
    "--enable-metrics"      = "true"
    "--enable-continuous-cloudwatch-log" = "true"
    # Install Python dependencies at job startup
    "--additional-python-modules" = "pyosmium==3.7.0,psycopg2-binary==2.9.9,requests==2.31.0,shapely==2.0.4"
  }

  max_capacity = 1      # 1 DPU for Python Shell (~$0.44/hr, job runs ~15-20 min)
  timeout      = 60     # minutes
  max_retries  = 1

  execution_property {
    max_concurrent_runs = 1  # never run overlapping jobs
  }

  tags = {
    Project     = "property-location-intelligence"
    Environment = "production"
    ManagedBy   = "terraform"
  }

  depends_on = [aws_s3_object.glue_script]
}


# ── EventBridge Weekly Schedule ───────────────────────────────
resource "aws_iam_role" "eventbridge_glue" {
  name = "eventbridge-trigger-glue-osm"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "scheduler.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "eventbridge_glue_inline" {
  name = "start-glue-job"
  role = aws_iam_role.eventbridge_glue.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["glue:StartJobRun"]
      Resource = [aws_glue_job.osm_ingest.arn]
    }]
  })
}

resource "aws_scheduler_schedule" "weekly_osm" {
  name       = "weekly-osm-philippines-ingest"
  group_name = "default"

  flexible_time_window {
    mode                      = "FLEXIBLE"
    maximum_window_in_minutes = 30    # run anytime in 30-min window (avoids Geofabrik peak)
  }

  schedule_expression          = "cron(0 2 ? * MON *)"    # Monday 02:00 UTC
  schedule_expression_timezone = "UTC"

  target {
    arn      = "arn:aws:glue:${var.aws_region}:${data.aws_caller_identity.current.account_id}:job/${aws_glue_job.osm_ingest.name}"
    role_arn = aws_iam_role.eventbridge_glue.arn

    input = jsonencode({
      Arguments = {
        "--OSM_PBF_URL" = "https://download.geofabrik.de/asia/philippines-latest.osm.pbf"
      }
    })
  }
}

data "aws_caller_identity" "current" {}


# ── Glue Job Failure Alarm ─────────────────────────────────────
resource "aws_cloudwatch_metric_alarm" "glue_job_failed" {
  alarm_name          = "osm-ingest-job-failed"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "glue.driver.aggregate.numFailedTasks"
  namespace           = "Glue"
  period              = 300
  statistic           = "Sum"
  threshold           = 1
  alarm_description   = "OSM ingest Glue job failed"
  treat_missing_data  = "notBreaching"

  dimensions = {
    JobName = aws_glue_job.osm_ingest.name
    Type    = "count"
  }
}


# ── Outputs ───────────────────────────────────────────────────
output "glue_job_name" {
  value = aws_glue_job.osm_ingest.name
}

output "glue_job_arn" {
  value = aws_glue_job.osm_ingest.arn
}

output "schedule_arn" {
  value = aws_scheduler_schedule.weekly_osm.arn
}
