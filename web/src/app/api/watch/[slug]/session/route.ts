// The watch page asks for the media cookie here, and again before it expires.
import { handleSession } from "@/lib/watch";
import { runtimeForRequest } from "@/lib/runtime";

export const dynamic = "force-dynamic";

export async function POST(request: Request, context: { params: Promise<{ slug: string }> }): Promise<Response> {
  const { slug } = await context.params;
  return handleSession(request, await runtimeForRequest(request), slug);
}
