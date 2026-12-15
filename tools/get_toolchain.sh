#!/bin/sh
# Fetch a pinned open FPGA toolchain (oss-cad-suite) into tools/oss-cad-suite.
# Pin: update OSS_CAD_SUITE_TAG deliberately; CI uses apt packages instead.
set -eu
OSS_CAD_SUITE_TAG="${OSS_CAD_SUITE_TAG:-2024-01-01}"
cd "$(dirname "$0")"
if [ -x oss-cad-suite/bin/yosys ]; then
    echo "oss-cad-suite already present: $(oss-cad-suite/bin/yosys -V)"
    exit 0
fi
url="https://github.com/YosysHQ/oss-cad-suite-build/releases/download/${OSS_CAD_SUITE_TAG}/oss-cad-suite-linux-x64-${OSS_CAD_SUITE_TAG//-/}.tgz"
echo "Downloading $url"
curl -fL "$url" -o oss-cad-suite.tgz
tar xzf oss-cad-suite.tgz
rm oss-cad-suite.tgz
echo "Installed: $(oss-cad-suite/bin/yosys -V)"
echo "Use: make sim_all IVERILOG=\$PWD/tools/oss-cad-suite/bin/iverilog VVP=\$PWD/tools/oss-cad-suite/bin/vvp YOSYS=\$PWD/tools/oss-cad-suite/bin/yosys NEXTPNR=\$PWD/tools/oss-cad-suite/bin/nextpnr-ecp5 ECPPACK=\$PWD/tools/oss-cad-suite/bin/ecppack"
