// Optional maintainer check. Requires locally available Ajv 8 and ajv-formats.
// Only Swift tests with injected paths exercise the ledger and planner.
const assert = require("node:assert/strict");
const { execFile } = require("node:child_process");
const { readFileSync, readdirSync } = require("node:fs");
const { join } = require("node:path");
const { promisify } = require("node:util");
const Ajv = require("ajv/dist/2020");
const addFormats = require("ajv-formats");

const docs = join(__dirname, "..", "docs");
const example = name => join(docs, "coordinator", name + ".json");
const read = file => readFileSync(file, "utf8");
const schemas = new Map();
for (const dir of [join(docs, "schemas"), join(docs, "coordinator", "schemas")]) {
    for (const file of readdirSync(dir).filter(f => f.endsWith(".schema.json"))) {
        const name = file.slice(0, -".schema.json".length);
        const bytes = read(join(dir, file));
        const schema = JSON.parse(bytes);
        assert.equal(schema.$schema, "https://json-schema.org/draft/2020-12/schema");
        // Compile each in isolation. The shared recommendation document uses
        // inherited types in conditionals. Decimal cents need float tolerance.
        const ajv = new Ajv({ strictTypes: name !== "recommendation", multipleOfPrecision: 8 });
        addFormats(ajv);
        schemas.set(name, { bytes, required: schema.required, validate: ajv.compile(schema) });
    }
}

function good(name, value) {
    const { validate } = schemas.get(name);
    assert(validate(value), name + " " + JSON.stringify(validate.errors));
    return value;
}

function bad(name, original, change) {
    const copy = structuredClone(original);
    change(copy);
    assert(!schemas.get(name).validate(copy), "Accepted malformed " + name + " " + change);
}

function examples() {
    for (const name of ["recommendation", "recommendation-defer", "recommendation-error",
                        "workload-request", "workload-response"]) {
        const value = JSON.parse(read(join(docs, "examples", name + ".json")));
        good(name.startsWith("recommendation") ? "recommendation" : name, value);
    }
    const input = {};
    for (const [key, file] of Object.entries({
        bindings: "bindings", "workload-request": "request", "routing-queue": "routing-queue",
        "routing-preferences": "routing-preferences", "t3-catalog": "t3-capabilities",
        "t3-verification": "t3-verified", "quota-policy": "quota-policy", outcomes: "outcomes"
    })) {
        input[key] = good(key, JSON.parse(read(example(file))));
        if (key !== "t3-catalog") bad(key, input[key], x => x.extra = true);
        bad(key, input[key], x => delete x[schemas.get(key).required[0]]);
    }
    good("routing-queue", JSON.parse(read(example("t3-queue"))));
    good("quota-policy", { quotaPolicyVersion: 1, reserves: [], burnBeforeResetMinutes: 1440 });
    good("t3-catalog", { inheritedProviderInstanceId: null, interactionMode: "plan",
                         runtimeMode: "auto", providers: [] });
    bad("bindings", input.bindings, x => x.bindings[0].model = "vendor/AUTO");
    bad("bindings", input.bindings, x => x.bindings[0].pool = "wallet");
    bad("routing-preferences", input["routing-preferences"], x => x.routes[0].model = "x..y");
    bad("routing-preferences", input["routing-preferences"], x => x.tasks[0].eligibleRouteIds = ["a", "a"]);
    bad("routing-queue", input["routing-queue"], x => x.jobs[0].maxCostUSD = 0.001);
    bad("routing-queue", input["routing-queue"], x => x.jobs[0].priority = 1000001);
    bad("workload-request", input["workload-request"], x => x.jobs = []);
    for (const name of ["workload-request", "routing-queue"]) {
        bad(name, input[name], x => x.policy = { maxConcurrentTotal: 64 });
    }
    bad("t3-catalog", input["t3-catalog"], x => x.providers[0].canRunChildTask = "yes");
    bad("t3-catalog", input["t3-catalog"], x => x.providers[0].omittedModels = -1);
    bad("t3-verification", input["t3-verification"], x => x.profiles[0].funding = "metered");
    bad("t3-verification", input["t3-verification"], x => x.routes[0].selector = "abc");
    bad("quota-policy", input["quota-policy"], x => x.burnBeforeResetMinutes = 1441);
    bad("quota-policy", input["quota-policy"], x => { delete x.burnBeforeResetMinutes; x.reserves = []; });
    bad("outcomes", input.outcomes, x => x.outcomes[0].outcome = "timeout");
    bad("outcomes", input.outcomes, x => x.outcomes[0].reservationId = x.outcomes[0].reservationId.toLowerCase());
    good("outcomes", { outcomesVersion: 1, outcomes: Array(512).fill(input.outcomes.outcomes[0]) });
}

function responses(fixtures) {
    for (const [name, values] of Object.entries(fixtures)) {
        for (const value of values) {
            good(name, value);
            bad(name, value, x => x.extra = 1);
            if (value.plan) good("workload-response", value.plan);
        }
    }
    const first = name => fixtures[name][0];
    bad("capabilities", first("capabilities"), x => x.commands.reserve[0].readOnly = true);
    bad("t3-inventory", first("t3-inventory"), x => x.instances[0].models[0].selector = "alias");
    bad("preferences-validation", first("preferences-validation"), x => x.valid = false);
    const preview = first("planning-response");
    bad("planning-response", preview, x => x.reservations = []);
    bad("planning-response", preview, x => delete x.targets[0].model);
    bad("planning-response", preview, x => x.plan.decisions[0].decision = "retry");
    bad("planning-response", preview, x => x.retryGuidance.j1.build.actions = ["launch"]);
    bad("planning-response", preview, x => x.retryGuidance.j1.build.actions = ["check_usage_after_reset"]);
    bad("planning-response", preview, x => x.quotaPolicy.pools[0].burnRank = 0);
    const held = fixtures["planning-response"].find(x => !x.dryRun);
    bad("planning-response", held, x => delete x.reservations);
    bad("reservations-response", first("reservations-response"), x => x.reservations[0].maxCostUSD = 1);
    bad("release-response", first("release-response"), x => delete x.released.id);
    const metered = structuredClone(first("release-response"));
    Object.assign(metered.released, { providerId: "openrouter", pool: "wallet", poolKey: "openrouter/wallet",
                                      funding: "metered", maxCostUSD: 0.29, maxSpendUSD: 1.25 });
    good("release-response", metered);
    bad("release-response", metered, x => delete x.released.maxSpendUSD);
    bad("release-response", metered, x => x.released.maxCostUSD = 0);
    bad("reconcile-response", first("reconcile-response"), x => x.results = ["released"]);
    bad("error", first("error"), x => x.error.code = "unknown");
    bad("error", first("error"), x => x.error.message = "private");
    for (const code of Object.keys(first("capabilities").errorExitCodes)) {
        good("error", { coordinatorVersion: 1, error: { code } });
    }
}

async function offline(helper) {
    // execFile leaves the pipe open. Reading even one byte would time out.
    async function invoke(...args) {
        const { stdout, stderr } = await promisify(execFile)(helper, args, { timeout: 5000 });
        assert.equal(stderr, "");
        return stdout;
    }
    const manifest = good("capabilities", JSON.parse(await invoke("capabilities", "--json")));
    assert.equal((await invoke("--version")).trim(), "agentmeter-coordinator " + manifest.cliVersion);
    assert.deepEqual(manifest.schemas, [...schemas.keys()].sort());
    for (const [name, { bytes }] of schemas) assert.equal(await invoke("schema", name), bytes);
    for (const args of [["schema"], ["schema", "../bindings"], ["schema", "Bindings"],
                        ["schema", "bindings", "--json"], ["capabilities", "--json", "--request", "-"]]) {
        await assert.rejects(invoke(...args), err => {
            assert.equal(err.code, 1);
            assert.equal(err.stdout, "");
            assert.equal(good("error", JSON.parse(err.stderr)).error.code, "invalid_arguments");
            return true;
        });
    }
    good("routing-preferences", JSON.parse(await invoke("preferences", "example")));
    good("preferences-validation", JSON.parse(await invoke("preferences", "validate",
        "--preferences", example("routing-preferences"), "--json")));
    const catalog = ["--catalog", example("t3-capabilities"), "--json"];
    good("t3-inventory", JSON.parse(await invoke("routes", "discover", ...catalog)));
    good("routing-preferences", JSON.parse(await invoke("preferences", "generate", ...catalog,
        "--verified", example("t3-verified"))));
}

async function main() {
    const [mode, path] = process.argv.slice(2);
    examples();
    if (mode === "--fixtures" && path) responses(JSON.parse(read(path)));
    else if (mode === "--helper" && path) await offline(path);
    else assert.equal(mode, undefined, "Use --fixtures FILE or --helper EXECUTABLE");
    console.log("Validated " + schemas.size + " standalone schemas and " + (mode || "example") + " cases");
}

main().catch(error => { console.error(error); process.exitCode = 1; });
