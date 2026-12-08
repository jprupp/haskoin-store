{-# LANGUAGE CPP #-}
#ifdef FALLBACK_CERTIFICATES
{-# LANGUAGE TemplateHaskell #-}
#endif

-- |
-- Module      : Haskoin.Store.Web.Certificates
-- Copyright   : (c) Haskoin Developers
-- License     : MIT
-- Maintainer  : jprupp@protonmail.ch
-- Stability   : experimental
-- Portability : POSIX
--
-- The certificate authorities that the store trusts for its only requests
-- to the outside: the prices of Blockchain.info ("Haskoin.Store.Web.Binfo").
--
-- A store trusts the certificates of the system it runs on, as found by
-- the TLS library (@SSL_CERT_FILE@, @SSL_CERT_DIR@,
-- @SYSTEM_CERTIFICATE_PATH@, then the usual files and folders under
-- @\/etc@). The static build of docs\/nix.md is one file that may run
-- where there are none at all: an empty container, or a system without
-- the package of certificates. Its prices would then fail at every
-- request. So that build, and only that one, carries a bundle of
-- authorities compiled in, Mozilla's as nixpkgs packages it, and uses it
-- when the system has no certificate at all ('chooseCertificates'). It
-- says so in one line of the log, with the bundle's version.
--
-- The system wins whenever it has any certificate: its owner may trust
-- fewer authorities than Mozilla, or add their own, and a bundle compiled
-- in grows old with the program. The bundle is never mixed with the
-- system's certificates for the same reason.
--
-- The bundle is compiled in with the Cabal flag @fallback-certificates@,
-- from the file that the macro @HASKOIN_STORE_CA_BUNDLE@ names, a string
-- of the preprocessor, and of the version of NSS that
-- @HASKOIN_STORE_CA_BUNDLE_VERSION@ gives; @nix\/static.nix@ sets the flag
-- and passes both to GHC with @-D@. (Variables of the environment do not
-- reach Template Haskell in that build, which runs it in a separate
-- program.) A build with the flag fails if either is missing or the file
-- holds no certificate. Without the flag,
-- as every other build, nothing is compiled in and the session is the
-- default one of wreq, as before.
module Haskoin.Store.Web.Certificates
  ( Bundle (..),
    readBundle,
    embeddedBundle,
    Certificates (..),
    chooseCertificates,
    newPriceSession,
  )
where

import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.X509 (SignedCertificate)
import Data.X509.CertificateStore (CertificateStore, listCertificates, makeCertificateStore)
import Data.X509.Memory (readSignedObjectFromMemory)
import Haskoin.Store.Log (Logger, logInfo)
import Network.Connection (TLSSettings (TLSSettings))
import Network.HTTP.Client.TLS (mkManagerSettings)
import Network.TLS qualified as TLS
import Network.TLS.Extra.Cipher qualified as TLS
import Network.Wreq.Session (Session)
import Network.Wreq.Session qualified as Wreq.Session
import System.X509 (getSystemCertificateStore)
#ifdef FALLBACK_CERTIFICATES
import Control.Monad (when)
import Data.ByteString.Char8 qualified as BC
import Data.FileEmbed (embedFile)
import Language.Haskell.TH (runIO)
import Language.Haskell.TH.Syntax (addDependentFile)
#endif

-- | A bundle of certificate authorities compiled into the program.
data Bundle = Bundle
  { -- | where the bundle comes from, for the log: @NSS 3.131.1@ for
    -- Mozilla's bundle of that release of NSS
    version :: !Text,
    -- | how many certificates it holds
    count :: !Int,
    -- | the certificates
    store :: !CertificateStore
  }

-- | A bundle of the given version from the certificates of a file of PEM
-- blocks. A block that is not a certificate is left out: 'count' says
-- how many were read.
readBundle :: Text -> ByteString -> Bundle
readBundle version pem =
  Bundle {version, count = length certificates, store = makeCertificateStore certificates}
  where
    certificates = readSignedObjectFromMemory pem :: [SignedCertificate]

-- | The bundle compiled into this program: 'Nothing' unless it was built
-- with the flag @fallback-certificates@, as the static build of
-- docs\/nix.md is.
embeddedBundle :: Maybe Bundle
#ifdef FALLBACK_CERTIFICATES
#if !defined(HASKOIN_STORE_CA_BUNDLE) || !defined(HASKOIN_STORE_CA_BUNDLE_VERSION)
#error "fallback-certificates needs HASKOIN_STORE_CA_BUNDLE and HASKOIN_STORE_CA_BUNDLE_VERSION"
#endif
embeddedBundle =
  Just $
    readBundle
      ("NSS " <> HASKOIN_STORE_CA_BUNDLE_VERSION)
      $( do
           let path = HASKOIN_STORE_CA_BUNDLE
           addDependentFile path
           pem <- runIO (BC.readFile path)
           let blocks = length (filter (== "-----BEGIN CERTIFICATE-----") (BC.lines pem))
           when (blocks == 0) . fail $ "fallback-certificates: no certificate in " <> path
           embedFile path
       )
#else
embeddedBundle = Nothing
#endif

-- | Which authorities the requests trust.
data Certificates
  = -- | those of the system, as the TLS library finds them (none, if it
    -- has none and the program has no bundle)
    SystemCertificates
  | -- | the bundle compiled in, as the system has no certificate at all
    BundledCertificates !Bundle

-- | The system's certificates whenever it has any, and otherwise the
-- bundle compiled in, if there is one.
chooseCertificates ::
  -- | the certificates of the system ('getSystemCertificateStore')
  CertificateStore ->
  -- | the bundle compiled in ('embeddedBundle')
  Maybe Bundle ->
  Certificates
chooseCertificates system = \case
  Just bundle | null (listCertificates system) -> BundledCertificates bundle
  _ -> SystemCertificates

-- | The session of HTTP for the prices of Blockchain.info. Without a
-- bundle compiled in it is wreq's default, which trusts the system's
-- certificates, as it always was. With one, the program looks at the
-- system's certificates first, and takes the bundle only if there are
-- none ('chooseCertificates'), and then logs it at the level of
-- information.
newPriceSession :: Logger -> IO Session
newPriceSession logger = case embeddedBundle of
  Nothing -> Wreq.Session.newAPISession
  Just _ -> do
    system <- getSystemCertificateStore
    case chooseCertificates system embeddedBundle of
      SystemCertificates -> Wreq.Session.newAPISession
      BundledCertificates bundle -> do
        logInfo logger $
          T.unwords
            [ "The system has no certificates of authorities: the requests to Blockchain.info",
              "trust the bundle built into this program,",
              bundle.version <> ",",
              "of " <> T.pack (show bundle.count) <> " certificates"
            ]
        Wreq.Session.newSessionControl Nothing $
          mkManagerSettings (TLSSettings (clientParams bundle.store)) Nothing

-- | What wreq's default session gives TLS, but for the authorities: those
-- of the defaults of crypton-connection (@TLSSettingsSimple@), which take
-- the system's. The name of the server is set for each connection by
-- crypton-connection, which replaces the empty one here.
clientParams :: CertificateStore -> TLS.ClientParams
clientParams authorities =
  (TLS.defaultParamsClient "" "")
    { TLS.clientSupported = TLS.defaultSupported {TLS.supportedCiphers = TLS.ciphersuite_default},
      TLS.clientShared = TLS.defaultShared {TLS.sharedCAStore = authorities}
    }
