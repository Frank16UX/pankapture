// The Mac app's API (SHARING.md §6). Everything is handled by one router so the
// contract lives in one place; see src/lib/api/router.ts.
import { handleApiRequest } from "@/lib/api/router";
import { ApiError, errorResponse } from "@/lib/api/http";
import { runtimeForRequest } from "@/lib/runtime";

export const dynamic = "force-dynamic";

async function handle(request: Request): Promise<Response> {
  try {
    return await handleApiRequest(request, await runtimeForRequest(request));
  } catch (error) {
    console.error("api setup failed", error);
    return errorResponse(new ApiError(500, "internal", "The server isn't set up correctly."));
  }
}

export { handle as GET, handle as POST, handle as PATCH, handle as PUT, handle as DELETE };
