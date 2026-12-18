output "registry_config" {
  description = "The Butterfly module's registry_config: the repository, and `current`, the tag the job moves."
  value = {
    repository_url = aws_ecr_repository.butterfly.repository_url
    tag            = "current"
  }
}

output "role_arn" {
  description = "The role the job runs as."
  value       = aws_iam_role.sync.arn
}

output "commands" {
  description = "Operator one-liners: `terraform output -json commands | jq -r .<key> | sh`."
  value = {
    set_source_key = "aws secretsmanager put-secret-value --region ${var.region} --secret-id ${aws_secretsmanager_secret.source_key.name} --secret-string file://<key.json from Datafold>"
    run            = "aws codebuild start-build --region ${var.region} --project-name ${aws_codebuild_project.sync.name} --query build.id --output text"
    logs           = "aws logs tail ${aws_cloudwatch_log_group.sync.name} --region ${var.region} --since 1d --format short"
    builds         = "aws codebuild list-builds-for-project --region ${var.region} --project-name ${aws_codebuild_project.sync.name} --query 'ids[:5]' --output text | xargs aws codebuild batch-get-builds --region ${var.region} --query 'builds[].[startTime,buildStatus,id]' --output table --ids"
    images         = "aws ecr describe-images --region ${var.region} --repository-name ${aws_ecr_repository.butterfly.name} --query 'sort_by(imageDetails,&imagePushedAt)[-5:].[imagePushedAt,imageTags]' --output json"
  }
}
