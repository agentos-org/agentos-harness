import assert from 'node:assert/strict';
import test from 'node:test';
import { remoteWindowMode } from '../src/remote_window.ts';
function withWindow(value,run){const previous=globalThis.window;globalThis.window=value;try{run();}finally{globalThis.window=previous;}}
test('sandbox admission supplies the remote mode without accessing parent DOM',()=>{
  for(const mode of ['harness','webshell','cli'])withWindow({agentosSandbox:{mode},get top(){throw new Error('Parent DOM is isolated');}},()=>assert.equal(remoteWindowMode(),mode));
});
test('URL parameters do not select the mode and local pages remain local',()=>{
  withWindow({location:{search:'?mode=webshell'}},()=>assert.equal(remoteWindowMode(),null));
  withWindow({agentosSandbox:{mode:'harness'},location:{search:'?mode=webshell'}},()=>assert.equal(remoteWindowMode(),'harness'));
});
