// The owner deletes a comment from the watch page.
import { handleCommentDelete } from "@/lib/watch";
import { runtimeForRequest } from "@/lib/runtime";

export const dynamic = "force-dynamic";

export async function DELETE(
  request: Request,
  context: { params: Promise<{ slug: string; comment: string }> },
): Promise<Response> {
  const { slug, comment } = await context.params;
  return handleCommentDelete(request, await runtimeForRequest(request), slug, comment);
}
