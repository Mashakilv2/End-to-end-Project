terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

# ============================================
# VPC AND SUBNETS
# ============================================

resource "aws_default_vpc" "Devops_VPC" {
  tags = {
    Name = "Devops_VPC"
  }
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [aws_default_vpc.Devops_VPC.id]
  }

  # Filter out us-east-1e (EKS doesn't support it)
  filter {
    name   = "availability-zone"
    values = ["us-east-1a", "us-east-1b", "us-east-1c", "us-east-1d", "us-east-1f"]
  }
}

# Get default security group
data "aws_security_group" "default" {
  vpc_id = aws_default_vpc.Devops_VPC.id
  name   = "default"
}

# ============================================
# EC2 INSTANCE
# ============================================

resource "aws_instance" "Devops_instance" {
  ami           = "resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
  instance_type = "t3.micro"

  # FIX: Specify VPC and security group
  subnet_id              = data.aws_subnets.default.ids[0]
  vpc_security_group_ids = [data.aws_security_group.default.id]

  tags = {
    Name = "HelloWorld"
  }
}

# ============================================
# RDS DATABASE
# ============================================

resource "aws_db_instance" "Devops_RDS" {
  allocated_storage    = 10
  db_name              = "mydb"
  engine               = "mysql"
  engine_version       = "8.0"
  instance_class       = "db.t3.micro"
  username             = "foo"
  password             = "foobarbaz"
  parameter_group_name = "default.mysql8.0"
  skip_final_snapshot  = true
  
  # Add VPC security group
  vpc_security_group_ids = [data.aws_security_group.default.id]
}

# ============================================
# LAMBDA FUNCTION
# ============================================

resource "aws_iam_role" "lambda_role" {
  name = "lambda-execution-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = {
        Service = "lambda.amazonaws.com"
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "lambda_basic_execution" {
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
  role       = aws_iam_role.lambda_role.name
}

resource "aws_lambda_function" "Devops_lambda" {
  function_name    = "my-lambda-function"
  role             = aws_iam_role.lambda_role.arn
  handler          = "index.handler"
  runtime          = "python3.11"
  filename         = "lambda_function.zip"
  source_code_hash = filebase64sha256("lambda_function.zip")

  depends_on = [
    aws_iam_role_policy_attachment.lambda_basic_execution
  ]

  tags = {
    Name = "Devops Lambda Function"
  }
}

output "function_arn" {
  value = aws_lambda_function.Devops_lambda.arn
}

# ============================================
# API GATEWAY (REMOVED DEPLOYMENT - IT'S EMPTY)
# ============================================

resource "aws_api_gateway_rest_api" "Devops_api" {
  name = "devops_api"
}

# REMOVED: Empty deployment causes errors
# You can add this back later when you have actual endpoints

output "api_id" {
  value       = aws_api_gateway_rest_api.Devops_api.id
  description = "API Gateway ID (deployment removed - no endpoints defined)"
}

# ============================================
# EKS CLUSTER - IAM ROLE
# ============================================

resource "aws_iam_role" "cluster" {
  name = "eks-cluster-devops-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = ["sts:AssumeRole", "sts:TagSession"]
      Effect = "Allow"
      Principal = {
        Service = "eks.amazonaws.com"
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster_AmazonEKSClusterPolicy" {
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
  role       = aws_iam_role.cluster.name
}

# ============================================
# EKS CLUSTER
# ============================================

resource "aws_eks_cluster" "Devops_eks_cluster" {
  name     = "Devops-eks-cluster"
  role_arn = aws_iam_role.cluster.arn
  version  = "1.31"

  access_config {
    authentication_mode = "API"
  }

  vpc_config {
    # FIX: Use filtered subnets (no us-east-1e)
    subnet_ids = data.aws_subnets.default.ids
  }

  depends_on = [
    aws_iam_role_policy_attachment.cluster_AmazonEKSClusterPolicy,
  ]
}

# ============================================
# EKS NODE GROUP - IAM ROLE
# ============================================

resource "aws_iam_role" "node" {
  name = "eks-node-group-devops-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = {
        Service = "ec2.amazonaws.com"
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "node_AmazonEKSWorkerNodePolicy" {
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
  role       = aws_iam_role.node.name
}

resource "aws_iam_role_policy_attachment" "node_AmazonEKS_CNI_Policy" {
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
  role       = aws_iam_role.node.name
}

resource "aws_iam_role_policy_attachment" "node_AmazonEC2ContainerRegistryReadOnly" {
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
  role       = aws_iam_role.node.name
}

# ============================================
# EKS NODE GROUP
# ============================================

resource "aws_eks_node_group" "devops_node_group" {
  cluster_name    = aws_eks_cluster.Devops_eks_cluster.name
  node_group_name = "devops-node-group"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = data.aws_subnets.default.ids

  scaling_config {
    desired_size = 2
    max_size     = 3
    min_size     = 1
  }

  instance_types = ["t3.medium"]

  update_config {
    max_unavailable = 1
  }

  depends_on = [
    aws_iam_role_policy_attachment.node_AmazonEKSWorkerNodePolicy,
    aws_iam_role_policy_attachment.node_AmazonEKS_CNI_Policy,
    aws_iam_role_policy_attachment.node_AmazonEC2ContainerRegistryReadOnly,
  ]

  tags = {
    Name = "devops-eks-nodes"
  }
}

# ============================================
# OUTPUTS
# ============================================

output "eks_cluster_endpoint" {
  value = aws_eks_cluster.Devops_eks_cluster.endpoint
}

output "eks_cluster_name" {
  value = aws_eks_cluster.Devops_eks_cluster.name
}

output "ec2_public_ip" {
  value = aws_instance.Devops_instance.public_ip
}

output "rds_endpoint" {
  value = aws_db_instance.Devops_RDS.endpoint
}