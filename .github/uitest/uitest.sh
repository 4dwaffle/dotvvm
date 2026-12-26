#!/bin/bash

PROGRAM='uitest.sh'
SHORTOPTS="h"
LONGOPTS="help,root:,config:,environment:,samples-profile:,samples-port:,samples-port-api:,trx-name:,shards:"
TEMP=$(getopt -o "$SHORTOPTS" -l "$LONGOPTS" -n "$PROGRAM" -- "$@")
if [ $? -ne 0 ]; then
        exit 1
fi
eval set -- "$TEMP"
unset TEMP

while true; do
    case "$1" in
        '-h' | '--help')
            cat <<EOF
Usage: $PROGRAM [options]

Options:
    -h, --help          Show this help.
    --root ROOT         Path to the repo root (default = \$DOTVVM_ROOT:-\$PWD).
    --config CONFIG     The build configuration (default = \$BUILD_CONFIGURATION:-Release).
    --environment ENV   The runtime ASP.NET Core configuration (default = Development).
    --samples-profile   (default = \$SAMPLES_PROFILE:-seleniumconfig.aspnetcorelatest.chrome.json).
    --samples-port      (default = 16019).
    --samples-port-api  (default = 50001).
    --trx-name          (default = ui-test-results.trx).
    --shards            How many browsers run the tests at once (default = 4). Shard N uses the port samples-port + N.
EOF
            shift
            exit 0
        ;;
        '--root')
            DOTVVM_ROOT="$2"
            shift 2
            continue
        ;;
        '--config')
            BUILD_CONFIGURATION="$2"
            shift 2
            continue
        ;;
        '--environment')
            ASPNETCORE_ENV="$2"
            shift 2
            continue
        ;;
        '--samples-profile')
            SAMPLES_PROFILE="$2"
            shift 2
            continue
        ;;
        '--samples-port')
            SAMPLES_PORT="$2"
            shift 2
            continue
        ;;
        '--samples-port-api')
            SAMPLES_PORT_API="$2"
            shift 2
            continue
        ;;
        '--trx-name')
            TRX_NAME="$2"
            shift 2
            continue
        ;;
        '--shards')
            SHARDS="$2"
            shift 2
            continue
        ;;
        '--')
            shift
            break
        ;;
        *)
            echo >&2 "Option '$1' is not recognized."
            exit 1
        ;;
    esac
done

if [ -n "$1" ]; then
    echo >&2 "Argument '$1' is invalid."
    exit 1
fi

# ==================
# config var setting
# ==================

ROOT=${DOTVVM_ROOT:-$(pwd)}
# override DOTVVM_ROOT in case this is a local build
export DOTVVM_ROOT=$ROOT

CONFIGURATION="${BUILD_CONFIGURATION:-Release}"
ASPNETCORE_ENV="${ASPNETCORE_ENV:-Production}"
FIRST_DISPLAY=42
SHARDS="${SHARDS:-4}"
SLN="$ROOT/ci/linux/Linux.sln"
TEST_RESULTS_DIR="$ROOT/artifacts/test"
SAMPLES_DIR="$ROOT/src/Samples/Tests/Tests"
SAMPLES_PROFILE="${SAMPLES_PROFILE:-seleniumconfig.aspnetcorelatest.chrome.json}"
SAMPLES_PORT="${SAMPLES_PORT:-16019}"
SAMPLES_PORT_API="${SAMPLES_PORT_API:-50001}"
TRX_NAME="${TRX_NAME:-ui-test-results.trx}"

echo "ROOT=$ROOT"
echo "SLN=$SLN"
echo "CONFIGURATION=$CONFIGURATION"
echo "ASPNETCORE_ENV=$ASPNETCORE_ENV"
echo "SHARDS=$SHARDS"
echo "TEST_RESULTS_DIR=$TEST_RESULTS_DIR"
echo "SAMPLES_DIR=$SAMPLES_DIR"
echo "SAMPLES_PROFILE=$SAMPLES_PROFILE"
echo "SAMPLES_PORT=$SAMPLES_PORT"
echo "SAMPLES_PORT_API=$SAMPLES_PORT_API"
echo "DOTVVM_TEST_PATH_BASE=$DOTVVM_TEST_PATH_BASE"

function start_group {
    echo "::group::$1"
}

function end_group {
    echo "::endgroup::"
}

function run_named_command {
    NAME=$1
    shift

    start_group $NAME
    echo "running '$@'"
    eval "$@"
    end_group
}

function ensure_named_command {
    NAME=$1
    run_named_command "$@"
    if [ $? -ne 0 ]; then
        echo >&2 "$NAME failed"
        exit 1
    fi
}

function clean_uitest {
    start_group "Kill processes"

    killall Xvfb dotnet chromium chromedriver 2>/dev/null
    rm /tmp/.X*-lock 2>/dev/null
    ps

    end_group
}

function wait_sample {
    PORT=$1
    while [[ true ]]; do
        HTTP_CODE=$(curl -L "localhost:$PORT/" -s -o /dev/null -w "%{http_code}")
        if [ $HTTP_CODE -eq 200 ]; then
            return
        elif [ $HTTP_CODE -eq 000 ]; then
            continue
        else
            echo >&2 "Failed to start the sample project. Got a ${HTTP_CODE}."
            exit 1
        fi
    done
}

function build_samples {
    PROJECT=$1

    dotnet build "$ROOT/${PROJECT}" \
        -p:WarningLevel=0 \
        --no-restore \
        --configuration "$CONFIGURATION"
    if [ $? -ne 0 ]; then
        echo >&2 "The ${PROJECT} sample project failed to build."
        exit 1
    fi

    echo "Project '${PROJECT}' compiled"
}

function start_samples {
    PROJECT=$1
    PORT=$2
    PID_VAR=$3

    dotnet run --project "$ROOT/${PROJECT}" \
        --no-build \
        --configuration "$CONFIGURATION" \
        -- \
        --urls "http://localhost:${PORT}/" \
        --environment "$ASPNETCORE_ENV" >/dev/null &

    PID=$!
    eval "$PID_VAR=$PID"
    ps -p $PID >/dev/null
    if [ $? -ne 0 ]; then
        echo >&2 "The ${PROJECT} sample project failed to start."
        exit 1
    fi
    echo >&2 "The ${PROJECT} sample project is starting with PID=${PID}."
    wait_sample $PORT
}

# seleniumconfig.json needs to be copied before the build of the sln
PROFILE_PATH="$SAMPLES_DIR/Profiles/$SAMPLES_PROFILE"

if [ ! -f "$PROFILE_PATH" ]; then
    echo >&2 "Profile '$PROFILE_PATH' doesn't exist."
    exit 1
fi
cp -f "$PROFILE_PATH" "$SAMPLES_DIR/seleniumconfig.json"

if [ -n "$DOTVVM_TEST_PATH_BASE" ]; then
    # tiiiny hack
    sed -i -E "s#http://localhost:([0-9]+)/#http://localhost:\1${DOTVVM_TEST_PATH_BASE}/#g" "$SAMPLES_DIR/seleniumconfig.json"
fi

clean_uitest

start_group "Start Xvfb"
{
    # one display per shard, so the browsers don't steal focus from each other
    XVFB_PIDS=()
    for ((i = 0; i < SHARDS; i++)); do
        Xvfb ":$((FIRST_DISPLAY + i))" -screen 0 1920x1080x16 &
        XVFB_PIDS+=($!)
    done
    sleep 1
    for pid in "${XVFB_PIDS[@]}"; do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo >&2 "Xvfb failed to start."
            exit 1
        fi
    done
    echo >&2 "Xvfb running with PIDs ${XVFB_PIDS[*]}."
}
end_group

start_group "Start samples"
{
    build_samples "src/Samples/Api.AspNetCoreLatest"
    build_samples "src/Samples/AspNetCoreLatest"

    start_samples "src/Samples/Api.AspNetCoreLatest" "${SAMPLES_PORT_API}" "SAMPLES_API_PID"
    SAMPLES_PIDS=()
    for ((i = 0; i < SHARDS; i++)); do
        start_samples "src/Samples/AspNetCoreLatest" "$((SAMPLES_PORT + i))" "SAMPLES_PID"
        SAMPLES_PIDS+=("$SAMPLES_PID")
    done
}
end_group

ps

if test $ASPNETCORE_ENV == "Development"; then
    test_env_filter="Category!=prod-only"
else
    test_env_filter="Category!=dev-only"
fi

if [[ ${SAMPLES_PROFILE,,} != *"aspnetcorelatest"* ]]; then
    test_env_filter="$test_env_filter&Category!=aspnetcore-latest-only"
fi


# the script creates a log group for each shard
{
    dotnet build "$SAMPLES_DIR" \
        --no-restore \
        --configuration "$CONFIGURATION" \
        -p:WarningLevel=0 &&
    pwsh "$ROOT/.github/uitest/Invoke-UITestShards.ps1" \
        -testAssembly "$ROOT/artifacts/bin/DotVVM.Samples.Tests/$CONFIGURATION/net8.0/DotVVM.Samples.Tests.dll" \
        -samplesPort "$SAMPLES_PORT" \
        -shardCount "$SHARDS" \
        -firstDisplay "$FIRST_DISPLAY" \
        -filter "Category!=owin-only&$test_env_filter" \
        -resultsDir "$TEST_RESULTS_DIR" \
        -trxName "$TRX_NAME"
    TESTS_EXIT_CODE=$?
}

kill "${XVFB_PIDS[@]}" "${SAMPLES_PIDS[@]}" "$SAMPLES_API_PID" 2>/dev/null
clean_uitest
exit $TESTS_EXIT_CODE
