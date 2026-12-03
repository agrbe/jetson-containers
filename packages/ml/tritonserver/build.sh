#!/usr/bin/env bash
set -ex

# =============================================================================
# Configuration
# =============================================================================
# The Dockerfile passes these as ARGs. The defaults repeat them so the script
# also runs by hand in a container started from the bedrock image.
TRITON_REPO=${TRITON_REPO:-https://github.com/triton-inference-server/server.git}
TRITON_REPO_DIR=${TRITON_REPO_DIR:-/tmp/server}
TRITON_BUILD_DIR=${TRITON_BUILD_DIR:-${TRITON_REPO_DIR}/build}
TRITON_INSTALL_DIR=${TRITON_INSTALL_DIR:-/opt/tritonserver}
# build.py defaults to 2x the CPU count, which runs out of memory on the Orin
# when several heavy C++ units compile at once.
BUILD_PARALLEL=${BUILD_PARALLEL:-$(nproc)}

echo "Building Triton Server ${TRITON_VERSION}"

# =============================================================================
# Build dependencies
# =============================================================================
# Subset of Triton's own Ubuntu build base (build.py, create_dockerfile_buildbase)
# that the bedrock image does not ship:
# - rapidjson, b64, re2, ssl, curl, archive, zlib, numa, uuid: libraries the
#   core links against (JSON, HTTP/gRPC, model repository, CPU affinity).
# - libboost-dev: header-only Boost used by the Python backend (shared memory).
# - patchelf: rewrites the rpath of the libraries copied into backends/.
# - pkg-config, autoconf, automake, libtool, build-essential: tools of the
#   third-party libraries (gRPC, protobuf, curl) that the core builds from source.
apt-get update
apt-get install -y --no-install-recommends \
        rapidjson-dev \
        libb64-dev \
        libre2-dev \
        libssl-dev \
        libboost-dev \
        libarchive-dev \
        zlib1g-dev \
        libnuma-dev \
        libcurl4-openssl-dev \
        uuid-dev \
        patchelf \
        pkg-config \
        autoconf \
        automake \
        libtool \
        build-essential
rm -rf /var/lib/apt/lists/*
apt-get clean

# =============================================================================
# GPU targets
# =============================================================================
# The Triton backend utilities read their targets from CUDA_ARCH_LIST; without
# it they build for 75/80/86/89/90/100/120 and skip Orin (87). Keep the value
# the environment already has and fall back to CUDA_ARCHITECTURES (e.g. "87"),
# which the cuda package exports into every image.
CUDA_ARCH_LIST="${CUDA_ARCH_LIST:-${CUDA_ARCHITECTURES}}"
# Triton splits the list on spaces only; jetson-containers writes "87;110", and
# an entry such as "87;110" would be dropped as invalid.
export CUDA_ARCH_LIST="${CUDA_ARCH_LIST//;/ }"

# =============================================================================
# Backend: TensorRT (always built)
# =============================================================================
# Serves TensorRT engines (.plan) directly from C++.
# /usr/local/tensorrt comes first because build.py also uses it as TRT_ROOT for
# the TensorRT-LLM backend: both backends must link the same libnvinfer, or an
# engine built by one will not load in the other.
TENSORRT_HOME=""
for dir in /usr/local/tensorrt /usr/local/cuda/targets/$(uname -m)-linux; do
    if [ -f "${dir}/include/NvInfer.h" ] && [ -f "${dir}/lib/libnvinfer.so" ] && [ -f "${dir}/lib/libnvinfer_plugin.so" ]; then
        TENSORRT_HOME="${dir}"
        break
    fi
done
if [ -z "${TENSORRT_HOME}" ]; then
    echo "ERROR: TensorRT (include/NvInfer.h, lib/libnvinfer.so, lib/libnvinfer_plugin.so) not found"
    exit 1
fi
echo "Using TensorRT home: ${TENSORRT_HOME}"

# The backend's find_library() only searches the system folders, where the
# bedrock image has no libnvinfer, so both libraries are passed as files.
# LIB_PATHS alone only adds -L and would not change which libnvinfer is linked.
BACKEND_ARGS=(
    --backend=tensorrt
    --extra-backend-cmake-arg="tensorrt:TRITON_TENSORRT_INCLUDE_PATHS=${TENSORRT_HOME}/include"
    --extra-backend-cmake-arg="tensorrt:TRITON_TENSORRT_LIB_PATHS=${TENSORRT_HOME}/lib"
    --extra-backend-cmake-arg="tensorrt:NVINFER_LIBRARY=${TENSORRT_HOME}/lib/libnvinfer.so"
    --extra-backend-cmake-arg="tensorrt:NVINFER_PLUGIN_LIBRARY=${TENSORRT_HOME}/lib/libnvinfer_plugin.so"
)
BACKENDS=(tensorrt)

# =============================================================================
# Backend: Python (always built)
# =============================================================================
# Runs models written as model.py (Whisper TRT-LLM, preprocessing, BLS). It is
# also the base of the vLLM backend, which is only a model.py.
# Its stub embeds the Python interpreter, so it needs the Python headers; check
# them here instead of failing after the core build.
PYTHON_INCLUDE=$(python3 -c 'import sysconfig; print(sysconfig.get_paths()["include"])')
if [ ! -f "${PYTHON_INCLUDE}/Python.h" ]; then
    echo "ERROR: Python.h not found in ${PYTHON_INCLUDE}"
    exit 1
fi

BACKEND_ARGS+=(--backend=python)
BACKENDS+=(python)

# =============================================================================
# Optional backends, in build order: onnxruntime pytorch tensorrtllm vllm
# =============================================================================
# Each one is built only when its framework is already installed in the image,
# so the same script serves any bedrock variant. A framework that is missing
# skips its backend; one that is present but incomplete stops the build.

# =============================================================================
# Backend: ONNX Runtime (built when the C/C++ ONNX Runtime is installed)
# =============================================================================
# Serves .onnx models with the CUDA and TensorRT execution providers.
# With TRITON_ONNXRUNTIME_LIB_PATHS set, the backend links the ONNX Runtime of
# the image. Without it, the backend's CMake tries to build ONNX Runtime from
# source inside a Docker image, which cannot run in this build.
# The onnxruntime package installs the C/C++ library and headers to
# /opt/onnxruntime/install and copies them to /usr/local. The pip wheel alone is
# not enough: it ships no headers.
ONNXRUNTIME_HOME=""
for dir in /usr/local /opt/onnxruntime/install; do
    if [ -f "${dir}/include/onnxruntime/onnxruntime_c_api.h" ] || [ -f "${dir}/lib/libonnxruntime.so" ]; then
        ONNXRUNTIME_HOME="${dir}"
        break
    fi
done

if [ -n "${ONNXRUNTIME_HOME}" ]; then
    # Half an install (headers without the library, or the reverse) is a broken
    # image, not a missing framework.
    if [ ! -f "${ONNXRUNTIME_HOME}/include/onnxruntime/onnxruntime_c_api.h" ] || [ ! -f "${ONNXRUNTIME_HOME}/lib/libonnxruntime.so" ]; then
        echo "ERROR: incomplete ONNX Runtime in ${ONNXRUNTIME_HOME} (needs include/onnxruntime/onnxruntime_c_api.h and lib/libonnxruntime.so)"
        exit 1
    fi
    echo "Using ONNX Runtime home: ${ONNXRUNTIME_HOME} ($(basename "$(readlink -f "${ONNXRUNTIME_HOME}/lib/libonnxruntime.so")"))"

    # build.py enables the TensorRT execution provider in the backend whenever
    # --enable-gpu is set. ONNX Runtime loads the provider library only when a
    # model asks for it, so a build without it still works for CUDA and CPU.
    if [ ! -f "${ONNXRUNTIME_HOME}/lib/libonnxruntime_providers_tensorrt.so" ]; then
        echo "WARNING: ONNX Runtime has no TensorRT execution provider; models that request it will fail to load"
    fi

    # In this mode the backend does not copy libonnxruntime.so or its providers
    # into backends/onnxruntime: they load from ${ONNXRUNTIME_HOME}/lib at run
    # time (checked by the smoke test below).
    BACKEND_ARGS+=(
        --backend=onnxruntime
        --extra-backend-cmake-arg="onnxruntime:TRITON_ONNXRUNTIME_INCLUDE_PATHS=${ONNXRUNTIME_HOME}/include/onnxruntime"
        --extra-backend-cmake-arg="onnxruntime:TRITON_ONNXRUNTIME_LIB_PATHS=${ONNXRUNTIME_HOME}/lib"
    )
    BACKENDS+=(onnxruntime)
else
    echo "Skipping ONNX Runtime backend: no C/C++ ONNX Runtime in /usr/local or /opt/onnxruntime/install"
fi

echo "Backends to build: ${BACKENDS[*]}"

# =============================================================================
# Source checkout
# =============================================================================
# A clean tree every time, so files from an earlier build never leak in. The
# tag pins the server; build.py then clones core, common and every backend at
# the matching release branch (e.g. r26.11 for 2.75.0).
rm -rf "${TRITON_REPO_DIR}"
git clone --depth 1 --branch "v${TRITON_VERSION}" "${TRITON_REPO}" "${TRITON_REPO_DIR}"
cd "${TRITON_REPO_DIR}"

# =============================================================================
# Build
# =============================================================================
# --no-container-build  the image is already a container, so compile here
#                       instead of inside the Docker build base of build.py.
# --enable-logging, --enable-stats, --enable-tracing
#                       server logs, per-model statistics, per-request tracing.
# --enable-metrics, --enable-cpu-metrics
#                       Prometheus endpoint (port 8002) with host CPU/memory.
#                       --enable-gpu-metrics stays off: it needs DCGM, which
#                       does not support the Jetson integrated GPU.
# --enable-gpu          CUDA support; it also turns on the device memory
#                       tracker of every backend, which links CUPTI.
# --endpoint=http/grpc  KServe v2 API on ports 8000 and 8001; build.py builds
#                       no endpoint by default.
# --backend=ensemble    chains models inside the server; only a core option.
# --backend=identity, square, repeat
#                       small test backends: transport, decoupled responses,
#                       streaming. Cheap to build and useful for smoke tests.
# "$@"                  extra build.py arguments, e.g. --dryrun or
#                       --no-core-build --no-force-clone to rebuild backends.
python3 build.py --no-container-build \
        --build-dir="${TRITON_BUILD_DIR}" \
        --install-dir="${TRITON_INSTALL_DIR}" \
        --build-parallel="${BUILD_PARALLEL}" \
        --enable-logging \
        --enable-stats \
        --enable-tracing \
        --enable-metrics \
        --enable-cpu-metrics \
        --enable-gpu \
        --endpoint=http \
        --endpoint=grpc \
        --backend=ensemble \
        --backend=identity \
        --backend=square \
        --backend=repeat \
        "${BACKEND_ARGS[@]}" \
        "$@"

# =============================================================================
# Python packages
# =============================================================================
# tritonclient is not produced by the server build; the Dockerfile and test.py
# import it, so install the release that matches the server.
uv pip install "tritonclient[all]==${TRITON_VERSION}"
# tritonserver (in-process Python API) and tritonfrontend (its HTTP/gRPC
# frontends) are built with the server; only container builds install them.
uv pip install "${TRITON_INSTALL_DIR}"/python/triton*.whl

# =============================================================================
# Smoke test
# =============================================================================
# The binary starts, every backend folder is in place and the client imports.
"${TRITON_INSTALL_DIR}/bin/tritonserver" --help > /dev/null
ls "${TRITON_INSTALL_DIR}"/backends

# Backends load framework libraries from the image (TensorRT, ONNX Runtime)
# instead of carrying copies. A library missing from the loader path would only
# show up when a model loads, so check every backend library now.
for lib in "${TRITON_INSTALL_DIR}"/backends/*/libtriton_*.so; do
    if ldd "${lib}" | grep "not found"; then
        echo "ERROR: unresolved libraries in ${lib}"
        exit 1
    fi
done
python3 -c 'import tritonclient.grpc, tritonclient.http; print("tritonclient OK")'

# =============================================================================
# Upload
# =============================================================================
# Publishes the build so install.sh can skip it next time.
# twine sends the tritonserver and tritonfrontend wheels to the pip index;
# tritonclient is not uploaded, since it already comes from PyPI.
# tarpack stores paths relative to TRITON_INSTALL_DIR and extracts them under
# TARPACK_PREFIX (/usr/local by default), so the install side must run:
#   mkdir -p /opt/tritonserver
#   TARPACK_PREFIX=/opt/tritonserver tarpack install tritonserver-<version>
# The tarball holds only this folder: the installed Python packages, the apt
# runtime libraries and TensorRT/ONNX Runtime are not in it.
# A failed upload does not fail the build.
twine upload --verbose "${TRITON_INSTALL_DIR}"/python/triton*.whl || \
  echo "failed to upload wheel to ${TWINE_REPOSITORY_URL}"
tarpack upload "tritonserver-${TRITON_VERSION}" "${TRITON_INSTALL_DIR}" || \
  echo "failed to upload tarball"

echo "Triton Server ${TRITON_VERSION} built in $((SECONDS / 60)) min"
