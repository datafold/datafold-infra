# Shared by every Terraform module and example (see .github/workflows/_terraform-module.yml).
config {
  call_module_type = "local"
}

plugin "terraform" {
  enabled = true
  preset  = "recommended"
}
