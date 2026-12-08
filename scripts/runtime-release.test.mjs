import assert from "node:assert/strict";
import {test} from "node:test";
import {verify} from "../infrastructure/runtime/verify-release.mjs";
test("release enforces ingress, privilege and connection budgets",()=>{
  const services={api:{read_only:true,security_opt:["no-new-privileges:true"],cap_drop:["ALL"]},frontend:{},ingress:{},postgres:{}};
  verify({services});
  assert.throws(()=>verify({services:{...services,auth:{}}}));
  assert.throws(()=>verify({services:{...services,api:{...services.api,ports:[8000]}}}));
  assert.throws(()=>verify({services},55,60));
  const outbox={type:"volume",source:"outbox",target:"/var/lib/deypay/outbox"};
  const screening={type:"bind",source:"/private/screening",target:"/opt/deypay/screening",read_only:true};
  verify({services:{...services,api:{...services.api,volumes:[outbox,screening]}}});
  assert.throws(()=>verify({services:{...services,frontend:{volumes:[outbox]}}}),/outbox/);
  assert.throws(()=>verify({services:{...services,api:{...services.api,volumes:[{...screening,read_only:false}]}}}),/read-only/);
});
test("local screening accepts only the pinned, reviewed dataset",async()=>{
  const {derive,PIN}=await import("../infrastructure/runtime/local-screening.mjs");
  assert.match(PIN.source,/^https:\/\/raw\.githubusercontent\.com\/django\/django\/[0-9a-f]{40}\//);
  assert.throws(()=>derive(Buffer.from("tampered")),/pinned Git blob/);
  assert.match(PIN.dataset_sha256,/^[0-9a-f]{64}$/);
  assert.equal("valid_until_unix" in PIN,false);
});
test("local screening covers policy-shaped passwords from a pinned supplement",async()=>{
  const {supplement,variants,compliant,SUPPLEMENT}=await import("../infrastructure/runtime/local-screening.mjs");
  const {readFileSync}=await import("node:fs");
  const entries=supplement();
  for(const entry of ["p@ssw0rd1","password1!","welcome@123","#edc4rfv"]) assert.ok(entries.includes(entry),entry);
  assert.ok(entries.every(compliant));
  assert.throws(()=>supplement("p@ssw0rd1\n"),/supplement/);
  // Line endings do not change the pin.
  const text=readFileSync(SUPPLEMENT,"utf8").replace(/\r\n/g,"\n");
  assert.deepEqual(supplement(text.replace(/\n/g,"\r\n")),entries);
  for(const candidate of ["password","password1","Password1!","pass1!","p@ss"]) assert.equal(compliant(candidate),false,candidate);
  const generated=variants(["password","dragon","abc","123456"]);
  for(const candidate of ["password1!","password@123","dragon2025!","p@ssw0rd1!","dr@g0n123!"]) assert.ok(generated.includes(candidate),candidate);
  assert.ok(generated.every(compliant));
  assert.ok(!generated.some(candidate=>candidate.startsWith("abc")||candidate.startsWith("123456")));
});
