import './lib/linkError'   // read a failed e-mail link before the app redirects
import React from 'react'
import ReactDOM from 'react-dom/client'
import { BrowserRouter } from 'react-router-dom'
import { Toaster } from 'react-hot-toast'
import { AuthProvider } from './context/AuthContext'
import { LiveProvider } from './components/Live'
import App from './App'
import IdleSignOut from './components/IdleSignOut'
import RootErrorBoundary from './components/RootErrorBoundary'
import './index.css'

window.__onaStarted = true
ReactDOM.createRoot(document.getElementById('root')).render(
  <React.StrictMode>
    <RootErrorBoundary>
    <BrowserRouter>
      <AuthProvider>
        <LiveProvider>
          <App />
          <IdleSignOut />
          <Toaster position="top-right" toastOptions={{ duration: 4000 }} />
        </LiveProvider>
      </AuthProvider>
    </BrowserRouter>
    </RootErrorBoundary>
  </React.StrictMode>,
)
