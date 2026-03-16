FROM helmunittest/helm-unittest:latest

# The base image has helm + helm-unittest plugin installed
# ENTRYPOINT is 'helm unittest' — we override to run our custom script
USER root
RUN apk add --no-cache bash

WORKDIR /charts

ENTRYPOINT ["/bin/bash"]
