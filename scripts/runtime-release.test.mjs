import assert from "node:assert/strict";
import {test} from "node:test";
import {verify} from "../infrastructure/runtime/verify-release.mjs";
test("release enforces ingress, privilege and connection budgets",()=>{
  const services={api:{read_only:true,security_opt:["no-new-privileges:true"],cap_drop:["ALL"]},frontend:{},ingress:{},postgres:{}};
  verify({services});
  assert.throws(()=>verify({services:{...services,auth:{}}}));
  assert.throws(()=>verify({services:{...services,api:{...services.api,ports:[8000]}}}));
  assert.throws(()=>verify({services},55,60));
});
