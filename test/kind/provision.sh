#!/bin/sh
set -e
# Shell syntax on purpose: exercises the transport running commands via sh -c.
mkdir -p /srv/kitchen && echo "I am a teapot" > /srv/kitchen/testfile
chmod 741 /srv/kitchen/testfile
