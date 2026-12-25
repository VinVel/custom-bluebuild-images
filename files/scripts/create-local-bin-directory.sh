#!/usr/bin/env bash

mkdir -p /usr/local/bin
semanage fcontext --add --equal /usr/bin /usr/local/bin
restorecon -Rv /usr/local/bin