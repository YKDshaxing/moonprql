import { createWorkerHandler } from "./worker_core.js";

const handleMessage = createWorkerHandler(() => import("./dist/moonprql_studio.js"));

self.addEventListener("message", async (event) => {
  const response = await handleMessage(event.data);
  self.postMessage(response);
});
