
terraform {
  required_providers {
    docker = {
      source  = "kreuzwerker/docker"
      version = "~> 3.0"
    }
  }
}

provider "docker" {
  host = "unix:///Users/mars/.docker/run/docker.sock"
}

resource "docker_network" "taskflow_network" {
  name = "taskflow-terraform-network"

  labels {
    label = "managed_by"
    value = "terraform"
  }
}

resource "docker_image" "nginx" {
  name         = "nginx:alpine"
  keep_locally = true
}

resource "docker_container" "taskflow" {
  name  = "taskflow-terraform-container"
  image = docker_image.nginx.image_id

  ports {
    internal = 80
    external = 8081
  }

  networks_advanced {
    name = docker_network.taskflow_network.name
  }

  labels {
    label = "managed_by"
    value = "terraform"
  }

  labels {
    label = "project"
    value = "TaskFlow-Lab3"
  }
}

output "app_url" {
  value = "http://localhost:8081"
}
