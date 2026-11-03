// Fixture-only host for the unmodified Tinycast runtime and repaired command.
// __fixtureBase64/__fixtureByteCount are supplied from the checked-in synthetic
// snapshot. No filesystem, clipboard, network, account or product API is bound.
globalThis.__proof = {latest:null, renders:0, failures:[], timers:new Map(), queue:[], reads:0, asyncCalls:0};
const fixturePath = "/synthetic-home/Library/Application Support/io.forit.dictate/Integrations/Tinycast/history-v1.json";
function answer(value) { return JSON.stringify({ok:true,value}); }
function unavailable(code) { return JSON.stringify({ok:false,error:"Synthetic fixture input unavailable",code}); }
globalThis.__tinycastHost = {
  invokeSync(api,method,encoded) {
    const args = JSON.parse(encoded);
    if (api !== "fs") throw new Error("No non-fixture API is implemented");
    if (["stat","open","readFile"].includes(method) && args[0] !== fixturePath) throw new Error("Not the synthetic fixture path");
    if (__fixtureMissing) return unavailable("ENOENT");
    if (method === "stat") return answer({size:__fixtureByteCount,mode:33188,mtimeMs:1793699940000,ctimeMs:1793699940000,atimeMs:1793699940000,birthtimeMs:1793699940000,_isFile:true,_isDirectory:false,_isSymbolicLink:false});
    if (method === "open") { __proof.reads=0; return answer(7); }
    if (method === "close") return answer(null);
    if (method === "readFile") return answer(__fixtureBase64);
    if (method === "read") {
      if (args[0] !== 7 || args[1] < __fixtureByteCount || args[2] !== null) throw new Error("Unexpected synthetic descriptor read");
      return answer(__proof.reads++ === 0 ? __fixtureBase64 : "");
    }
    throw new Error("Unsupported fixture operation: " + method);
  },
  invoke() { __proof.asyncCalls++; throw new Error("No action API is bound to the static specimen"); },
  log() {}, render(session,tree) { __proof.latest=tree; __proof.renders++; },
  failed(session,error) { __proof.failures.push(String(error)); },
  navigationDepthChanged() {}, finished() {}, fieldCommand() {},
  startTimer(id,ms,repeats) { __proof.timers.set(String(id),!!repeats); __proof.queue.push(String(id)); },
  clearTimer(id) { __proof.timers.delete(String(id)); }
};
globalThis.__tinycastCompile = function(code,filename) {
  return (0,eval)("(function(exports,require,module,__filename,__dirname){\n"+code+"\n})");
};
globalThis.__proofPump = function() {
  while (__proof.queue.length) {
    const id=__proof.queue.shift();
    if (!__proof.timers.has(id)) continue;
    const repeats=__proof.timers.get(id);
    if (!repeats) __proof.timers.delete(id);
    __tinycast.fireTimer(id);
    if (repeats && __proof.timers.has(id)) __proof.queue.push(id);
    return true;
  }
  return false;
};
