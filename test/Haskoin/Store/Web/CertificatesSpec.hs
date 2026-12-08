{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

module Haskoin.Store.Web.CertificatesSpec (spec) where

import Data.ByteString.Char8 qualified as BC
import Haskoin.Store.Web.Certificates
import Test.Hspec

-- | One certificate authority in PEM, ISRG Root X2, as Mozilla's bundle
-- holds it, and a block of PEM that is not a certificate.
pem :: BC.ByteString
pem =
  BC.unlines
    [ "ISRG Root X2",
      "-----BEGIN CERTIFICATE-----",
      "MIICGzCCAaGgAwIBAgIQQdKd0XLq7qeAwSxs6S+HUjAKBggqhkjOPQQDAzBPMQsw",
      "CQYDVQQGEwJVUzEpMCcGA1UEChMgSW50ZXJuZXQgU2VjdXJpdHkgUmVzZWFyY2gg",
      "R3JvdXAxFTATBgNVBAMTDElTUkcgUm9vdCBYMjAeFw0yMDA5MDQwMDAwMDBaFw00",
      "MDA5MTcxNjAwMDBaME8xCzAJBgNVBAYTAlVTMSkwJwYDVQQKEyBJbnRlcm5ldCBT",
      "ZWN1cml0eSBSZXNlYXJjaCBHcm91cDEVMBMGA1UEAxMMSVNSRyBSb290IFgyMHYw",
      "EAYHKoZIzj0CAQYFK4EEACIDYgAEzZvVn4CDCuwJSvMWSj5cz3es3mcFDR0HttwW",
      "+1qLFNvicWDEukWVEYmO6gbf9yoWHKS5xcUy4APgHoIYOIvXRdgKam7mAHf7AlF9",
      "ItgKbppbd9/w+kHsOdx1ymgHDB/qo0IwQDAOBgNVHQ8BAf8EBAMCAQYwDwYDVR0T",
      "AQH/BAUwAwEB/zAdBgNVHQ4EFgQUfEKWrt5LSDv6kviejM9ti6lyN5UwCgYIKoZI",
      "zj0EAwMDaAAwZQIwe3lORlCEwkSHRhtFcP9Ymd70/aTSVaYgLXTWNLxBo1BfASdW",
      "tL4ndQavEi51mI38AjEAi/V3bNTIZargCyzuFJ0nN6T5U6VR5CmD1/iQMVtCnwr1",
      "/q4AaOeMSQ+2b1tbFfLn",
      "-----END CERTIFICATE-----",
      "-----BEGIN NOT A CERTIFICATE-----",
      "AAAA",
      "-----END NOT A CERTIFICATE-----"
    ]

-- | Which of the two a choice is, as text, for the expectations.
chosen :: Certificates -> String
chosen = \case
  SystemCertificates -> "system"
  BundledCertificates b -> "bundle " <> show b.version

spec :: Spec
spec = describe "Haskoin.Store.Web.Certificates" $ do
  let bundle = readBundle "test 1" pem
  it "reads the certificates of a bundle and leaves out the rest" $
    bundle.count `shouldBe` 1
  it "takes the system's certificates when it has any, bundle or not" $ do
    chosen (chooseCertificates bundle.store (Just bundle)) `shouldBe` "system"
    chosen (chooseCertificates bundle.store Nothing) `shouldBe` "system"
  it "takes the bundle when the system has no certificate" $
    chosen (chooseCertificates mempty (Just bundle)) `shouldBe` "bundle \"test 1\""
  it "takes the system's, even with none, when there is no bundle" $
    chosen (chooseCertificates mempty Nothing) `shouldBe` "system"
  -- Nothing without the flag fallback-certificates, as the suite is
  -- built; the bundle of nixpkgs with it
  it "has a bundle compiled in only with certificates" $
    fmap (.count) embeddedBundle `shouldNotBe` Just 0
