// =============================================================================
// MariaDB ColumnStore CI pipeline — Jsonnet, evaluated by the CI server.
// =============================================================================
//
// The server reads this file directly: there is no generated YAML to commit
// or keep in sync.  Check a change locally with `woodpecker-cli lint`.
//
// This replaces .drone.jsonnet, which the CI server does not read.  The one
// structural
// difference: .drone.jsonnet generated EVERY pipeline of the matrix for
// BOTH events (`events = ["pull_request", "cron"]`), so a PR paid for the
// full nightly matrix.  Here the matrix is split by trigger:
//
//   prMatrix       — what every pull request pays for.  Deliberately small.
//   nightlyMatrix  — the broad matrix (all platforms, extra servers,
//                    sanitizers, clang/libc++/gcc-toolset, regression,
//                    upgrade).  Currently EMPTY: only designed for.
//
// Every workflow also runs nightly on the default branch, through its
// `crons:` below.
//
// Workflow topology (one workflow per matrix entry):
//
//   0. checkout-server         — the CI server clones MariaDB/server into
//                                /mdb/<builddir>, then this repository into
//                                its storage/columnstore/columnstore
//   1. submodules              — init the engine's own submodules
//   3. build                   — bootstrap_mcs.sh: build + package MCS
//   3b. cmapi-build            — build the CMAPI package (parallel with build)
//   4. createrepo / pkg        — assemble the repo + buildinfo into the
//                                workspace result dir
//   5. publish-*               — aws s3 sync the result dir to cspkg
//   6. test groups             — smoke / cmapi / mtr (see testGroups below);
//                                each group is <run> + <log> + publish-<log>;
//                                the last group's logs also after a cancel
//
// The steps of the test groups name their `inputs`, so a restart of the failed
// workflows goes on at the test that failed, on any agent: from a clean
// checkout, with the packages the first run published.  A step before them
// names none: if one of those failed, its workflow runs from the start.
//
// Every test group installs the packages the pipeline just published, so
// the publish steps are load-bearing, not just artefact retention.
//
// Naming: Drone step names had spaces ("cmapi build", "publish pkg").
// Woodpecker resolves depends_on by exact name, so they are dashed here
// ("cmapi-build", "publish-pkg").
//
// Env var mapping from Drone (used throughout):
//   DRONE_BUILD_NUMBER  -> CI_PIPELINE_NUMBER; CI_PIPELINE_FIRST_NUMBER for
//                          what is published, the same in all restarts of a run
//   DRONE_COMMIT        -> CI_COMMIT_SHA
//   DRONE_SOURCE_BRANCH -> CI_COMMIT_SOURCE_BRANCH
//   DRONE_REPO          -> CI_REPO
//   /drone/src          -> $CI_WORKSPACE
//
// ${CI_...} is filled in by the server when it reads this file; $${...} is
// left to the step's shell.  Only what the server does not know (CI_WORKSPACE,
// the shell's own variables) and names people choose (branches) need the
// latter.  $NAME and $(...) are the shell's as they are.

local current_branch = 'stable-23.10';

local builddir = 'verylongdirnameforverystrangecpackbehavior';

// The MariaDB server tree, with this engine in its place, lives in the
// workspace volume, which is created per pipeline run and removed with it.
// Its base is /mdb, which the build scripts themselves hardcode
// (createrepo.sh, run_regression.sh, run_infer.sh): the CI server clones the
// server into /mdb/<builddir> (`checkout`) and this repository into
// storage/columnstore/columnstore inside it (`workspace`).
local mdbRoot = '/mdb';
local serverTree = mdbRoot + '/' + builddir;

local get_build_command(command) =
  'bash ' + mdbRoot + '/' + builddir + '/storage/columnstore/columnstore/build/' + command + ' ';

// ---------------------------------------------------------------------------
// Build variants.  `flag` goes to bootstrap_mcs.sh, `env` prepends a compiler
// bootstrap to the build step.  The PR matrix uses neither; they exist so the
// nightly matrix can be filled in without touching any step definition.
// ---------------------------------------------------------------------------
local clang(version) = [
  get_build_command('install_clang_deb.sh ' + version),
  get_build_command('update-clang-version.sh ' + version + ' 100'),
  get_build_command('install_libc++.sh ' + version),
  'export CC=/usr/bin/clang',
  'export CXX=/usr/bin/clang++',
];

local customEnvCommandsMap = {
  'clang-20': clang('20'),
};

local customEnvCommands(envkey) = std.get(customEnvCommandsMap, envkey, []);

// 'Regr' variants are the regression half of the split sanitizer stages.
// Distinct keys give them their own result path, so the two halves
// publish/install independently.
local customBuildFlagsMap = {
  ASan: '--asan',
  ASanRegr: '--asan',
  TSAN: '--tsan',
  UBSan: '--ubsan',
  UBSanRegr: '--ubsan',
  MSan: '--msan',
  libcpp: '--libcpp --skip-unit-tests',
  'gcc-toolset': '--gcc-toolset-for-rocky-8',
};

local customBuildFlags(buildKey) = std.get(customBuildFlagsMap, buildKey, '');

// errorprone if we pass --custom-cmake-flags twice, the last one will win
local customBootstrapParamsMap = {
  //'ubuntu:24.04': "--custom-cmake-flags '-DCOLUMNSTORE_ASAN_FOR_UNITTESTS=YES'",
};

local customBootstrapParams(platform) = std.get(customBootstrapParamsMap, platform, '');

local default_upgrade_versions = ['10.6.15-10', '10.6.24-20'];
local default_arch_versions = {
  arm64: default_upgrade_versions,
  amd64: default_upgrade_versions,
};

local upgrade_test_lists = {
  rockylinux8: default_arch_versions,
  rockylinux9: default_arch_versions,
  rockylinux10: default_arch_versions,
  debian12: default_arch_versions,
  debian13: default_arch_versions,
  'ubuntu22.04': default_arch_versions,
  'ubuntu24.04': default_arch_versions,
  'ubuntu26.04': default_arch_versions,
};

// Time limits.  The server stops a step past its `timeout:` and marks it
// `timeout`; the *log step after it still collects its logs.  Each limit holds
// the container's preparation and the test itself.
local step_timeout = {
  smoke: '1h',  // normally minutes
  mtr: '5h30m',  // ASan full suite runs ~4h sometimes
  cmapi: '1h30m',  // ~15m under ASan
  upgrade: '1h30m',  // normally minutes
  regression: '3h30m',  // per regression test: slow for sanitizer builds
};
// The preparation keeps a shorter limit of its own inside the step, so that a
// hung package install does not take the hours meant for the test.
local prepare_timeout = '1800';  // 30m; package installs normally ~10m

local awsEnv = {
  AWS_ACCESS_KEY_ID: { from_secret: 'aws_access_key_id' },
  AWS_SECRET_ACCESS_KEY: { from_secret: 'aws_secret_access_key' },
  AWS_REGION: 'us-east-1',
  AWS_DEFAULT_REGION: 'us-east-1',
};

local dockerSocket = '/var/run/docker.sock:/var/run/docker.sock';

// Where packages, test logs and the compiler cache go. By default the
// MariaDB cspkg / cs-sccache buckets. A CI server can redirect them without a
// change here by exporting, to every step:
//
//   STRATIM_PKGS_S3         s3:// root for packages and logs
//   STRATIM_PKGS_URL        https:// root the test containers install from
//   STRATIM_SCCACHE_BUCKET  bucket for sccache
//
// Under them every repository gets its own prefix (<root>/<owner>/<repo>/),
// so one CI user per repository can be limited to its own objects. The
// values are shell expansions, resolved when the step runs.
local pkgsS3Root = '$${STRATIM_PKGS_S3:-s3://cspkg}$${STRATIM_PKGS_S3:+/${CI_REPO}}';
local pkgsUrlRoot = '$${STRATIM_PKGS_URL:-https://cspkg.s3.amazonaws.com}$${STRATIM_PKGS_URL:+/${CI_REPO}}';
local sccacheEnv = [
  'export SCCACHE_BUCKET="$${STRATIM_SCCACHE_BUCKET:-cs-sccache}"',
  'export SCCACHE_REGION=us-east-1',
  'export SCCACHE_S3_USE_SSL=true',
];

// ---------------------------------------------------------------------------
// Pipeline.
//
// spec fields:
//   platform     — distro image key, e.g. 'ubuntu:26.04'
//   server       — branch of MariaDB/server to build against, e.g. '11.8'
//   arch         — 'amd64' (arm64 runners are not wired up yet)
//   event        — 'pull_request' or 'cron'; drives both the trigger and the
//                  S3 artefact prefix
//   buildKey     — key into customBuildFlagsMap, '' for a vanilla build
//   envKey       — key into customEnvCommandsMap, '' for the distro default
//   testGroups   — which test groups to run, any of
//                  'smoke' / 'cmapi' / 'mtr' / 'upgrade' / 'regression'
//   ignoreFailure — step names whose failure must not fail the pipeline.
//                  Defaults to the known-flaky survivability test.
// ---------------------------------------------------------------------------
local Pipeline(spec) = {
  local platform = spec.platform,
  local server = spec.server,
  local arch = std.get(spec, 'arch', 'amd64'),
  local event = spec.event,
  local buildKey = std.get(spec, 'buildKey', ''),
  local envKey = std.get(spec, 'envKey', ''),
  local testGroups = std.get(spec, 'testGroups', ['smoke', 'cmapi', 'mtr']),
  local ignoreFailure = std.get(spec, 'ignoreFailure', ['test400.sh']),

  local pkg_format = if std.split(platform, ':')[0] == 'rockylinux' then 'rpm' else 'deb',
  local img = if platform == 'rockylinux:8' then platform else 'detravi/' + std.strReplace(platform, '/', '-'),
  local platformKey = std.strReplace(std.strReplace(platform, ':', ''), '/', '-'),

  // The per-pipeline artefact directory name; also the S3 leaf and the
  // sccache key component, so every variant stays isolated from the others.
  local result = platformKey +
                 (if envKey != '' then '_' + envKey else '') +
                 (if buildKey != '' then '_' + buildKey else ''),

  local branchp = current_branch + '/',
  // Of the first run: a restart installs the packages that one published.
  local eventDir = event + '/${CI_PIPELINE_FIRST_NUMBER}',

  local packages_url = pkgsUrlRoot + '/' + branchp + eventDir + '/' + server,
  local repo_pkg_url_no_res = pkgsUrlRoot + '/' + branchp + eventDir + '/' + server + '/' + arch + '/',

  local pipeline = self,

  local ignored(name) = std.member(ignoreFailure, name),

  // A step whose failure is tolerated must still be visibly red, hence
  // `failure: ignore` rather than a swallowed exit code.
  local tolerate(name) = if ignored(name) then { failure: 'ignore' } else {},

  // Log-collecting steps run whether or not the tested step passed.  If one of
  // them fails, a restart runs the test again with it, whose container is gone.
  local alwaysRun = { when: [{ status: ['success', 'failure'] }] },

  // These run after a failure too, but need nothing of the steps before them but
  // files: a restart runs them again without the others.
  local alone = { on_restart: 'alone' },

  // The tests install what is published, in a container of their own: of the
  // steps before them they need no files, only the checkout.
  local checkoutOnly = { inputs: [], outputs: {} },

  // A *log step copies the logs and cores of the test container to <result>/,
  // which has to be there.  Three outputs, as one over a limit is not kept as a
  // whole: the stacks and sanitizer reports, the cores, and all else.  The names
  // are those core_dumps/*.sh give them.
  local core = result + '/core/*_core_dump.*',
  local crashFiles = [
    core + '.dump',
    core + '.html',
    result + '/core/asan[._]*',
    result + '/core/ubsan[._]*',
    result + '/**/*_callstacks.txt',
  ],
  local without(paths) = ['!' + p for p in paths],
  local collectsLogs = {
    inputs: [],
    commands: ['mkdir -p ' + result] + super.commands,
    outputs: {
      crash: { path: crashFiles, keep: '30d' },
      cores: { path: [core] + without(crashFiles), keep: '3d' },
      logs: [result] + without([core] + crashFiles),
    },
  },

  publishLogs(anchor):: pipeline.publish(anchor) {
    inputs: [{ step: anchor, output: o, optional: true } for o in ['logs', 'crash', 'cores']],
    commands: ['mkdir -p ' + result] + super.commands,
    outputs: {},
  } + alone,

  publish(anchor, nameSuffix='', eventPath=eventDir):: {
    name: 'publish-' + anchor + nameSuffix,
    depends_on: [anchor, 'createrepo'],
    image: 'amazon/aws-cli:2.22.30',
    environment: awsEnv,
    commands: [
      'sleep 10',
      'ls -lR ' + result,

      // Drop stale .deb/.rpm of OTHER versions from this prefix, so a rebuilt
      // package number never leaves two candidate versions in one repo.
      'source ' + mdbRoot + '/' + builddir + '/storage/columnstore/columnstore/VERSION && ' +
      'CURRENT_VERSION=$${COLUMNSTORE_VERSION_MAJOR}.$${COLUMNSTORE_VERSION_MINOR}.$${COLUMNSTORE_VERSION_PATCH} && ' +
      'aws s3 rm ' + pkgsS3Root + '/' + branchp + eventPath + '/' + server + '/' + arch + '/' + result + '/ ' +
      '--recursive ' +
      '--exclude "*" ' +
      '--include "*columnstore*.deb" ' +
      '--include "*columnstore*.rpm" ' +
      '--exclude "*$${CURRENT_VERSION}*.deb" ' +
      '--exclude "*$${CURRENT_VERSION}*.rpm" ' +
      '--only-show-errors',

      'aws s3 sync ' + result + '/ ' + pkgsS3Root + '/' + branchp + eventPath + '/' + server + '/' + arch + '/' + result + ' --only-show-errors',
      'echo "Data uploaded to: ' + pkgsS3Root + '/' + branchp + eventPath + '/' + server + '/' + arch + '/' + result + '/"',
    ],
  } + alwaysRun,

  // The nightly regression sweep vs. the short PR smoke set.
  local regression_tests = if event == 'cron' then [
    'test000.sh',
    'test001.sh',
    'test005.sh',
    'test006.sh',
    'test007.sh',
    'test008.sh',
    'test009.sh',
    'test010.sh',
    'test011.sh',
    'test012.sh',
    'test013.sh',
    'test014.sh',
    'test023.sh',
    'test201.sh',
    'test202.sh',
    'test203.sh',
    'test204.sh',
    'test210.sh',
    'test211.sh',
    'test212.sh',
    //  "test222.sh", FIXME: restore the test
    'test297.sh',
    'test299.sh',
    'test400.sh',
    'test500.sh',
  ] else [
    'test000.sh',
    'test001.sh',
  ],

  local mdb_server_versions = upgrade_test_lists[platformKey][arch],

  local indexes(arr) = std.range(0, std.length(arr) - 1),

  local execInnerDocker(command, containerName, flags='') =
    'docker exec ' + flags + ' -t ' + containerName + ' ' + command,

  // `result` disambiguates the workflows of a single pipeline: they share
  // CI_PIPELINE_NUMBER and bind-mount the same host docker socket, so a bare
  // "smoke<N>" would collide -- and report_test_stage.sh's cleanup trap
  // (docker rm -f) would kill the other workflow's container.
  local getContainerName(stepname) = stepname + '-' + result + '${CI_PIPELINE_NUMBER}',

  local prepareTestContainer(containerName, do_setup, do_install, do_install_builddeps) =
    'sh -c "apk add bash && timeout ' + prepare_timeout + ' ' + get_build_command('prepare_test_container.sh') +
    ' --container-name ' + containerName +
    ' --docker-image ' + img +
    ' --result-path ' + result +
    ' --packages-url ' + packages_url +
    ' --do-setup ' + std.toString(do_setup) +
    ' --do-install ' + std.toString(do_install) +
    ' --do-install-builddeps ' + std.toString(do_install_builddeps) +
    (if result == 'ubuntu24.04_clang-20_libcpp' then ' --install-libcpp ' else '') +
    '"',

  local reportTestStage(containerName, stage) =
    'sh -c "apk add bash && ' + get_build_command('report_test_stage.sh') +
    ' --container-name ' + containerName +
    ' --result-path ' + result +
    ' --stage ' + stage + '"',

  // ---- test steps -------------------------------------------------------
  smoke:: {
    name: 'smoke',
    timeout: step_timeout.smoke,
    depends_on: ['publish-pkg'],
    image: 'docker:28.2.2',
    volumes: [dockerSocket],
    commands: [
      prepareTestContainer(getContainerName('smoke'), true, true, true),
      get_build_command('run_smoke.sh') +
      ' --container-name ' + getContainerName('smoke'),
    ],
  } + checkoutOnly + tolerate('smoke'),

  smokelog:: {
    name: 'smokelog',
    depends_on: ['smoke'],
    image: 'docker:28.2.2',
    volumes: [dockerSocket],
    commands: [reportTestStage(getContainerName('smoke'), 'smoke')],
  } + collectsLogs + alwaysRun + tolerate('smoke'),

  cmapitest:: {
    name: 'cmapi-test',
    timeout: step_timeout.cmapi,
    depends_on: ['publish-cmapi-build'],
    image: 'docker:git',
    volumes: [dockerSocket],
    environment: {
      PYTHONPATH: '/usr/share/columnstore/cmapi/deps',
    },
    commands: [
      prepareTestContainer(getContainerName('cmapi'), true, true, true),
      'apk add bash && ' +
      get_build_command('run_cmapi_test.sh') +
      ' --container-name ' + getContainerName('cmapi') +
      ' --pkg-format ' + pkg_format,
    ],
  } + checkoutOnly + tolerate('cmapi-test'),

  cmapilog:: {
    name: 'cmapilog',
    depends_on: ['cmapi-test'],
    image: 'docker:28.2.2',
    volumes: [dockerSocket],
    commands: [reportTestStage(getContainerName('cmapi'), 'cmapi')],
  } + collectsLogs + alwaysRun + tolerate('cmapi-test'),

  mcs_cli_docs_check:: {
    name: 'mcs-cli-docs-check',
    depends_on: ['publish-cmapi-build'],
    image: 'docker:git',
    volumes: [dockerSocket],
    commands: [
      prepareTestContainer(getContainerName('cmapi-docs'), true, true, true),
      'apk add bash && ' +
      get_build_command('check_mcs_cli_docs.sh') +
      ' --container-name ' + getContainerName('cmapi-docs'),
    ],
  } + checkoutOnly,

  mtr:: {
    name: 'mtr',
    timeout: step_timeout.mtr,
    // Serialised behind smoke on purpose: both drive a container on the same
    // runner, and a broken build should surface as a smoke failure first.
    // Guarded like regression's mtr dependency: a testGroups list without
    // 'smoke' would otherwise emit a dangling depends_on, which Woodpecker
    // rejects outright.
    depends_on: if std.member(testGroups, 'smoke') then ['smoke'] else ['publish-pkg'],
    image: 'docker:git',
    volumes: [dockerSocket],
    // MTR_FULL_SUITE is a workflow parameter (see `params` above).
    commands: [
      prepareTestContainer(getContainerName('mtr'), true, true, true),
      'apk add bash && ' +
      get_build_command('run_mtr.sh') +
      ' --container-name ' + getContainerName('mtr') +
      ' --distro ' + platform +
      ' --run-as-extern' +
      ' --triggering-event ' + event +
      ' --full-mtr ${MTR_FULL_SUITE}' +
      (if std.endsWith(result, 'ASan') then ' --run-as-extern' else ''),
    ],
  } + checkoutOnly + tolerate('mtr'),

  mtrlog:: {
    name: 'mtrlog',
    depends_on: ['mtr'],
    image: 'docker:28.2.2',
    volumes: [dockerSocket],
    commands: [reportTestStage(getContainerName('mtr'), 'mtr')],
  } + collectsLogs + alwaysRun + tolerate('mtr'),

  upgrade(version):: {
    name: 'upgrade-test-from-' + version,
    timeout: step_timeout.upgrade,
    depends_on: ['publish-pkg', 'publish-cmapi-build'],
    image: 'docker:28.2.2',
    volumes: [dockerSocket],
    environment: {
      UPGRADE_TOKEN: { from_secret: 'es_token' },
    },
    commands: [
      prepareTestContainer(getContainerName('upgrade') + version, false, false, false),
      execInnerDocker(
        'bash -c "./upgrade_setup_' + pkg_format + '.sh ' +
        version + ' ' + result + ' ' + arch + ' ' + repo_pkg_url_no_res +
        ' $${UPGRADE_TOKEN} ' + server + '"',
        getContainerName('upgrade') + version
      ),
    ],
  } + checkoutOnly + tolerate('upgrade'),

  upgradelog:: {
    name: 'upgradelog',
    depends_on: std.map(function(v) 'upgrade-test-from-' + v, mdb_server_versions),
    image: 'docker:28.2.2',
    volumes: [dockerSocket],
    commands: ['echo'] + std.map(
      function(ver) reportTestStage(getContainerName('upgrade') + ver, 'upgrade_' + ver),
      mdb_server_versions
    ),
  } + collectsLogs + alwaysRun + tolerate('upgrade'),

  regression(name, depends_on):: {
    name: name,
    timeout: step_timeout.regression,
    depends_on: depends_on,
    image: 'docker:git',
    volumes: [dockerSocket],
    environment: {
      REGRESSION_TIMEOUT: { from_secret: 'regression_timeout' },
      REGRESSION_REF_AUX: current_branch,
    },
    commands: [
      prepareTestContainer(getContainerName('regression'), true, true, true),

      // REGRESSION_REF can be empty if there is no appropriate branch in the
      // regression repository; then try a branch named as the one we PR,
      // and finally fall back to the engine branch.
      'export REGRESSION_REF=$${REGRESSION_REF:-$(git ls-remote https://github.com/mariadb-corporation/mariadb-columnstore-regression-test --h --sort origin "refs/heads/$${CI_COMMIT_SOURCE_BRANCH}" | sed "s#.*refs/heads/##")}',
      'export REGRESSION_REF=$${REGRESSION_REF:-$REGRESSION_REF_AUX}',
      'echo "$REGRESSION_REF"',

      'apk add bash && ' +
      get_build_command('run_regression.sh') +
      ' --container-name ' + getContainerName('regression') +
      ' --test-name ' + name +
      (if ignored(name) || ignored('regression') then ' --ignore-cores' else '') +
      ' --distro ' + platform +
      ' --regression-branch $REGRESSION_REF' +
      ' --regression-timeout $${REGRESSION_TIMEOUT}',
    ],
  } + checkoutOnly + alwaysRun + alone + (if ignored(name) || ignored('regression') then { failure: 'ignore' } else {}),

  // All tests of the chain share one container: if this fails, a restart runs
  // all of them again.
  regressionlog:: {
    name: 'regressionlog',
    depends_on: regression_tests,
    image: 'docker:28.2.2',
    volumes: [dockerSocket],
    commands: [reportTestStage(getContainerName('regression'), 'regression')],
  } + collectsLogs + alwaysRun + tolerate('regression'),

  // ---- test step groups -------------------------------------------------
  // The log step of a group also removes its test container.  In the last
  // group both log steps are finalizers: they run after a cancel and after the
  // workflow's own timeout too.  The groups before it keep theirs in place,
  // as finalizers wait for all other steps: their logs would come, and their
  // containers go, only once the last group is done.
  // The timeouts add up to the hour the server gives finalizers at most.
  local logSteps(group, log) =
    if group == testGroups[std.length(testGroups) - 1]
    then [log { on_finish: true, timeout: '45m' }, pipeline.publishLogs(log.name) { on_finish: true, timeout: '15m' }]
    else [log, pipeline.publishLogs(log.name)],

  local smoke_steps = [pipeline.smoke] + logSteps('smoke', pipeline.smokelog),
  local cmapi_steps = [pipeline.cmapitest] + logSteps('cmapi', pipeline.cmapilog) +
                      (if platform == 'rockylinux:9' && arch == 'amd64' && server == '10.6-enterprise'
                       then [pipeline.mcs_cli_docs_check] else []),
  local mtr_steps = [pipeline.mtr] + logSteps('mtr', pipeline.mtrlog),
  // The regression chain is serial: the first test waits for the given
  // dependencies, every other test waits for the previous one.  When mtr also
  // runs, regression additionally waits for it, serialising the two heavy
  // test groups onto one runner.
  local regression_first_deps = ['publish-pkg', 'publish-cmapi-build'] +
                                (if std.member(testGroups, 'mtr') then ['mtr'] else []),
  local regression_steps =
    [
      pipeline.regression(regression_tests[i],
                          if i == 0 then regression_first_deps else [regression_tests[i - 1]])
      for i in indexes(regression_tests)
    ] +
    logSteps('regression', pipeline.regressionlog),
  local upgrade_steps =
    [pipeline.upgrade(mdb_server_versions[i]) for i in indexes(mdb_server_versions)] +
    (if std.length(mdb_server_versions) == 0 then []
     else logSteps('upgrade', pipeline.upgradelog)),

  local groupSteps = {
    smoke: smoke_steps,
    cmapi: cmapi_steps,
    mtr: mtr_steps,
    upgrade: upgrade_steps,
    regression: regression_steps,
  },
  local test_steps = std.flattenArrays([groupSteps[g] for g in testGroups]),

  // `pkg latest` is a moving pointer to the newest nightly artefacts; a PR
  // must never move it.
  local publish_latest_steps = if event == 'cron' then [pipeline.publish('pkg', '-latest', 'latest')] else [],

  // ---- pipeline ---------------------------------------------------------
  name: std.join('-', [
    if event == 'pull_request' then 'pr' else event,
    platformKey,
    server,
  ] + (if buildKey != '' then [buildKey] else [])
    + (if envKey != '' then [envKey] else [])),

  labels: {
    platform: 'linux/' + arch,
  },

  // What a manual run, a cron or the API may set; any other run gets the
  // defaults.  The server puts them into every step's environment.
  params: {
    SERVER_REF: { default: server, description: 'branch or 40-hex commit of MariaDB/server to build against' },
    MTR_FULL_SUITE: { default: 'false', options: ['false', 'true'], description: 'run the whole MTR suite, not only the CI one' },
  },

  // The CI server resolves SERVER_REF to one commit per pipeline (every
  // variant, approval and restart builds the same server, and the pipeline
  // says when it moved since the last one) and clones it before this
  // repository, which lands in the server's storage/columnstore/columnstore.
  workspace: { base: mdbRoot, path: builddir + '/storage/columnstore/columnstore' },
  checkout: [{
    repo: 'MariaDB/server',
    name: 'server',
    ref: '${SERVER_REF}',
    path: builddir,
    submodules: { skip: ['storage/rocksdb/rocksdb', 'wsrep-lib'] },
  }],

  // Every workflow also runs nightly on the default branch.  For the PR ones
  // that measures their stages on the same tree every day (the baseline the CI
  // server's own features are judged against) and keeps the compiler cache warm
  // for the next pull request.  The server owns the schedule: it reads it from
  // this file on a push to the default branch.
  crons: {
    nightly: { schedule: '30 0 * * *' },
  },

  when: [
    if event == 'pull_request'
    then { event: ['pull_request', 'manual'], branch: current_branch }
    else { event: ['cron'], branch: current_branch },
  ],

  clone: {
    git: {
      image: 'woodpeckerci/plugin-git',
      settings: {
        recursive: false,
        depth: 10,
        partial: false,
      },
    },
  },

  steps: [
    {
      name: 'submodules',
      image: 'alpine/git:2.49.0',
      commands: [
        'git config --global --add safe.directory "$${CI_WORKSPACE}"',
        'git submodule update --init --recursive',
        'git config cmake.update-submodules no',
        // The server's cmake would init its submodules left out, and put
        // the server's pin of this engine over this checkout.
        'git -C ' + serverTree + ' config cmake.update-submodules no',
        'git rev-parse HEAD',
      ],
    },
    {
      name: 'build',
      depends_on: ['submodules'],
      image: img,
        environment: awsEnv {
        DEBIAN_FRONTEND: 'noninteractive',
      },
      // errorprone if we pass --custom-cmake-flags twice, the last one will win
      commands: ['mkdir ' + mdbRoot + '/' + builddir + '/' + result] + sccacheEnv + [
                  'export SCCACHE_S3_KEY_PREFIX="$${STRATIM_SCCACHE_BUCKET:+sccache/${CI_REPO}/}' +
                  result + current_branch + server + arch + '"',
                ] +
                customEnvCommands(envKey) +
                [
                  'bash -c "set -o pipefail && ' +
                  get_build_command('bootstrap_mcs.sh') +
                  '--build-type RelWithDebInfo ' +
                  '--distro ' + platform + ' ' +
                  '--build-packages --install-deps --sccache ' +
                  '--build-path ' + mdbRoot + '/' + builddir + '/builddir ' +
                  ' ' + customBootstrapParams(platform) +
                  ' ' + customBuildFlags(buildKey) +
                  ' 2>&1 | ' + get_build_command('ansi2txt.sh') +
                  mdbRoot + '/' + builddir + '/' + result + '/build.log "',
                ],
    },
    {
      name: 'cmapi-build',
      depends_on: ['submodules'],
      image: img,
        environment: {
        DEBIAN_FRONTEND: 'noninteractive',
        CMAPI_GIT_REVISION: '${CI_COMMIT_SHA}',
      },
      commands: [
        get_build_command('build_cmapi.sh') + ' --distro ' + platform,
      ],
    },
    {
      name: 'createrepo',
      depends_on: ['build', 'cmapi-build'],
      image: img,
        commands: [
        get_build_command('createrepo.sh') + ' --result ' + result,
      ],
    } + alwaysRun,
    {
      name: 'pkg',
      depends_on: ['createrepo'],
      image: 'alpine/git:2.49.0',
      commands: [
        'cd ' + mdbRoot + '/' + builddir,
        'echo "engine: ${CI_COMMIT_SHA}" > buildinfo.txt',
        'echo "server: $(git rev-parse HEAD)" >> buildinfo.txt',
        'echo "buildNo: ${CI_PIPELINE_NUMBER}" >> buildinfo.txt',
        'echo "serverBranch: $${CI_CHECKOUT_SERVER_REF}" >> buildinfo.txt',
        'echo "serverRepo: $${CI_CHECKOUT_SERVER_REMOTE}" >> buildinfo.txt',
        'echo "engineBranch: $${CI_COMMIT_SOURCE_BRANCH:-$${CI_COMMIT_BRANCH}}" >> buildinfo.txt',
        'echo "engineRepo: ${CI_REPO_URL}" >> buildinfo.txt',
        'mv buildinfo.txt ./' + result + '/',
        'yes | cp -vr ./' + result + '/. "$${CI_WORKSPACE}/' + result + '/"',
        'ls -l "$${CI_WORKSPACE}/' + result + '"',
        'echo "check columnstore package:"',
        'ls -l "$${CI_WORKSPACE}/' + result + '" | grep columnstore',
      ],
    } + alwaysRun,
  ] + [
    pipeline.publish('cmapi-build'),
    pipeline.publish('pkg'),
  ] + publish_latest_steps + test_steps,
};

// ---------------------------------------------------------------------------
// The per-PR matrix.  Small on purpose: a pull request pays for two distro
// families (deb + rpm) on the newest supported server, and for the three
// fast test groups only.  Everything else belongs to nightly.
// ---------------------------------------------------------------------------
local prMatrix = [
  { platform: 'ubuntu:26.04', server: '11.8', event: 'pull_request', testGroups: ['smoke', 'cmapi', 'mtr'] },
  { platform: 'rockylinux:9', server: '11.8', event: 'pull_request', testGroups: ['smoke', 'cmapi', 'mtr'] },
];

// ---------------------------------------------------------------------------
// The nightly matrix.  EMPTY BY DESIGN — nightly is not generated yet.
//
// Everything a nightly entry needs is already implemented above (the broad
// platform/server sweep, the sanitizer and compiler variants via
// buildKey/envKey, the `upgrade` and `regression` test groups, the `latest`
// publish that only fires on `event: 'cron'`).  Turning nightly on is a
// matter of listing the entries here, e.g.:
//
//   local nightlyMatrix = [
//     { platform: p, server: '10.6-enterprise', event: 'cron',
//       testGroups: ['smoke', 'cmapi', 'mtr', 'upgrade', 'regression'] }
//     for p in ['rockylinux:8', 'rockylinux:9', 'rockylinux:10',
//               'debian:12', 'ubuntu:22.04', 'ubuntu:24.04']
//   ] + [
//     { platform: 'ubuntu:24.04', server: '10.6-enterprise', event: 'cron',
//       buildKey: k, testGroups: ['smoke', 'cmapi', 'mtr'],
//       ignoreFailure: ['cmapi-test', 'upgrade', 'test400.sh'] }
//     for k in ['ASan', 'UBSan']
//   ];
//
// Still unported from .drone.jsonnet, and needed before the nightly list is
// filled in: the dockerfile/dockerhub publish chain with the multi-node MTR
// that depends on it (rockylinux:8 + gcc-toolset only), the Infer/SAST
// pipeline, and the Slack notification pipeline that fans in from every
// nightly workflow.
// ---------------------------------------------------------------------------
local nightlyMatrix = [];

// The server takes an object of workflows by name.
{
  [w.name]: { [k]: w[k] for k in std.objectFields(w) if k != 'name' }
  for w in std.map(Pipeline, prMatrix + nightlyMatrix)
}
