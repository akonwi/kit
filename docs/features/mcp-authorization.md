# MCP authorization

An MCP server configured with OAuth needs the user to approve access in a
browser the first time Kit connects to it, and again if its saved credential
is rejected. Kit asks through the client attached to the session, so the
browser opens on the user's machine whether the Kit server runs there or
elsewhere.

## Flow

1. A tool call uses the MCP server, and the server asks for authorization.
2. The session shows an **Authorize the _name_ MCP server** request in place of
   the composer, with the page to open. The tool call shows that it is waiting.
3. Open the page: press Return with the field empty in the terminal client, or
   choose **Open** on the Mac (the link is also clickable, and the page opens
   by itself the first time). On the iPhone, choose **Continue**.
4. Approve access. The page redirects the browser to
   `http://127.0.0.1:53173/mcp/callback`.
   - The client showing the request receives that redirect on its own machine
     and answers with it, so Kit continues on its own. On the Mac, any browser
     works, not only Kit's.
   - If another program holds the address, the Mac app receives the redirect
     only in Kit's own browser, and the request says so. The iPhone app asks
     you to close the other app and try again.
   - The terminal client may run on another machine than your browser, or find
     the address taken. The browser then shows an error page, or says it is
     not the redirect Kit is waiting for. Copy the page's whole address, not
     only the code, and paste it into the field.
5. Kit exchanges the code on the server and saves the credential in the
   server's home. The tool call continues.

Cancelling the request, or sending a message to the session instead of
answering it, fails the tool call. Kit checks that a received or
pasted redirect belongs to this authorization before using it.

## Limits

- The request waits up to five minutes, including while no client is
  attached. A client that attaches in that time shows it. After that the tool
  call fails, and using the server again starts a new authorization.
- Only the session's own conversation can ask. A subagent using its session's
  MCP servers fails with an explanation, and keeps any saved credential; use
  the server from the session first.
- [Print mode](print-mode.md) cannot answer the request.
- The server never opens a browser and never listens for the redirect.
- The page must be https.
