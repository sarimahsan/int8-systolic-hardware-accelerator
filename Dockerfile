FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    gcc \
    git \
    iverilog \
    make \
    python3 \
    python3-pip \
    python3-venv \
    verilator \
    yosys \
 && rm -rf /var/lib/apt/lists/*

RUN python3 -m pip install --no-cache-dir --break-system-packages \
    cocotb \
    numpy \
    pytest \
    pyyaml

WORKDIR /workspace
COPY . /workspace

CMD ["bash", "-c", "SIM=icarus ASSERT_ON=1 pytest tb/ -v"]
