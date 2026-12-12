// The password form on a protected video posts here.
import { handleUnlock } from "@/lib/watch";
import { runtimeForRequest } from "@/lib/runtime";

export const dynamic = "force-dynamic";

export async function POST(request: Request, context: { params: Promise<{ slug: string }> }): Promise<Response> {
  const { slug } = await context.params;
  return handleUnlock(request, await runtimeForRequest(request), slug);
}
