variable "project_id" {
  description = "Project of the Butterfly deployment; the repository and the job go here too."
  type        = string
}

variable "region" {
  description = "Region of the Butterfly deployment (Cloud Run); the repository and the job go here too."
  type        = string
  default     = "us-central1"
}

variable "butterfly_name" {
  description = "The Butterfly module's `name`. Names the repository and the job, and is how the job finds the deployment it rolls."
  type        = string
  default     = "butterfly"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,19}$", var.butterfly_name))
    error_message = "butterfly_name must match the module's name: lowercase letters, digits and hyphens, at most 20 characters, starting with a letter."
  }
}

variable "source_image" {
  description = "Datafold's Butterfly image without a tag, as Datafold gave it to you (<host>/<project>/<repository>/butterfly)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+$", var.source_image))
    error_message = "source_image must be an image path without tag or digest."
  }
}

variable "follow_tag" {
  description = "The source tag to follow. Its image's version label names the build to copy and deploy."
  type        = string
  default     = "master"
}

variable "schedule" {
  description = "When the job runs: a cron expression in UTC. A run that finds nothing new takes seconds."
  type        = string
  default     = "7 */2 * * *"
}

variable "deploy" {
  description = "false: copy new builds only. true: also migrate and roll the Butterfly deployment onto them. Set true once Butterfly runs on `current`; set false to hold the deployment on its build."
  type        = bool
  default     = false
}
