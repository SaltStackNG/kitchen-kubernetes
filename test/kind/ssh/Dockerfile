# Debian with openssh-server for the container.ssh functional tests.
# Host keys are removed: the driver generates them when the pod starts.
FROM debian:12
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openssh-server \
 && rm -rf /var/lib/apt/lists/* /etc/ssh/ssh_host_*
