# Changelog

## 0.4.0 (2026-12-17)


### Features

* **aws-ecs-fargate:** Add an environments pool on ECS isolated tasks
* **aws-ecs-fargate:** Deploy into an existing network and use a customer-managed RDS key

## 0.3.0 (2026-11-19)


### Features

* **aws-ecs-fargate:** Add a metrics collector to Managed Prometheus and record ECS Exec sessions on purpose
* **aws-ecs-fargate:** Output the ACM validation records on their own

## 0.2.0 (2026-11-17)


### ⚠ BREAKING CHANGES

* Split workers into scheduler, diffs and thunderbolt classes
* Run workers as fixed floor classes, with bursts on Container Apps

### Features

* Add image-sync examples that copy and deploy new Butterfly builds
* Run workers as fixed floor classes, with bursts on Container Apps
* Split workers into scheduler, diffs and thunderbolt classes


### Bug Fixes

* **gcp-cloud-run:** Print the record body in the log commands

## 0.1.0 (2026-10-13)


### Features

* Release first version
