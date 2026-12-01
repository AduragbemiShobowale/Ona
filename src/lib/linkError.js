// A failed e-mail link (expired, already used, or replaced by a newer one) comes back from Supabase with
// the reason in the address (#error=access_denied&error_code=otp_expired&...). The app redirects to the
// sign-in page straight away, which would lose it, so it is read once here, before anything renders.
function read() {
  try {
    const h = new URLSearchParams((window.location.hash || '').replace(/^#/, ''))
    const s = new URLSearchParams(window.location.search)
    const code = h.get('error_code') || s.get('error_code')
    const desc = h.get('error_description') || s.get('error_description')
    if (!code && !desc) return null
    window.history.replaceState(null, '', window.location.pathname)
    return { code, desc, reset: window.location.pathname.startsWith('/reset') }
  } catch { return null }
}

let pending = read()

// Returns the message once (the next screen shows it), then forgets it.
export function takeLinkError() {
  const e = pending
  pending = null
  if (!e) return null
  if (e.reset) return { text: 'That reset link has expired or was already used. Each link works once, for one hour. Ask for a new one.', to: '/forgot', action: 'Send a new reset link' }
  return { text: 'That link has expired or was already used. Sign in if you have already confirmed your e-mail, or create your account again to get a new link.', to: '/register', action: 'Get a new link' }
}
