# Changelog

## 0.4.2 (2026-12-21)


### Bug Fixes

* **azure-container-apps:** Point the usage example at a current release

## 0.4.1 (2026-12-04)


### Bug Fixes

* **azure-container-apps:** Start the environments launcher by its entrypoint command

## 0.4.0 (2026-12-03)


### Features

* **azure-container-apps:** Deploy into an existing network and use an existing database
* **azure-container-apps:** Run agent environments in Container Apps Sandboxes

## 0.3.0 (2026-11-16)


### Features

* **azure-container-apps:** Grant metrics readers and name the subscription in commands

## 0.2.1 (2026-11-13)


### Bug Fixes

* **azure-container-apps:** Run the image-sync migration with the migrate job's own template

## 0.2.0 (2026-10-23)


### ⚠ BREAKING CHANGES

* Split workers into scheduler, diffs and thunderbolt classes
* Run workers as fixed floor classes, with bursts on Container Apps

### Features

* Add image-sync examples that copy and deploy new Butterfly builds
* Run workers as fixed floor classes, with bursts on Container Apps
* Split workers into scheduler, diffs and thunderbolt classes


### Bug Fixes

* **gcp-cloud-run:** Print the record body in the log commands
* Otel logs and full deployments for ACA

## 0.1.0 (2026-10-07)


### Features

* Release first version
