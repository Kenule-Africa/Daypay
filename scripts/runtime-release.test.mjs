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
});
