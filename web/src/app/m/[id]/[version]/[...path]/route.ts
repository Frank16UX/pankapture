// The media gate (SHARING.md §7).
import { handleMediaRequest } from "@/lib/media/gate";
import { runtimeForRequest } from "@/lib/runtime";

export const dynamic = "force-dynamic";

type Context = { params: Promise<{ id: string; version: string; path: string[] }> };

async function handle(request: Request, context: Context): Promise<Response> {
  return handleMediaRequest(request, await runtimeForRequest(request), await context.params);
}

export { handle as GET, handle as HEAD };
