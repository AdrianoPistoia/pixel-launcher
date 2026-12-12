package com.adrip.pixel_launcher.shell;

import android.content.Context;
import android.os.Build;
import androidx.annotation.NonNull;
import io.github.muntashirakon.adb.AbsAdbConnectionManager;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.security.KeyFactory;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.PrivateKey;
import java.security.SecureRandom;
import java.security.cert.Certificate;
import java.security.cert.CertificateFactory;
import java.security.spec.PKCS8EncodedKeySpec;
import java.util.Date;
import java.util.Random;
import android.sun.security.x509.*;

/**
 * Cliente ADB propio (libadb-android): empareja y conecta por Wi-Fi TLS, solo para LANZAR el server (Server.java);
 * los comandos van por el server, no por ADB. Clave y certificado persisten en filesDir (privado, sin backup).
 */
public class AdbBridge extends AbsAdbConnectionManager {
    private static AdbBridge instance;
    private final PrivateKey key;
    private final Certificate cert;
    public final boolean loadedFromDisk;

    public static synchronized AdbBridge get(Context c) throws Exception {
        if (instance == null) instance = new AdbBridge(c.getApplicationContext());
        return instance;
    }

    private AdbBridge(Context c) throws Exception {
        setApi(Build.VERSION.SDK_INT);
        File kf = new File(c.getFilesDir(), "adb.key"), cf = new File(c.getFilesDir(), "adb.crt");
        if (kf.exists() && cf.exists()) {
            byte[] kb = read(kf);
            key = KeyFactory.getInstance("RSA").generatePrivate(new PKCS8EncodedKeySpec(kb));
            try (FileInputStream in = new FileInputStream(cf)) {
                cert = CertificateFactory.getInstance("X.509").generateCertificate(in);
            }
            loadedFromDisk = true;
            return;
        }
        KeyPairGenerator g = KeyPairGenerator.getInstance("RSA");
        g.initialize(2048, SecureRandom.getInstance("SHA1PRNG"));
        KeyPair kp = g.generateKeyPair();
        key = kp.getPrivate();
        String alg = "SHA512withRSA";
        Date from = new Date(), to = new Date(System.currentTimeMillis() + 10L * 365 * 86400000);
        X500Name name = new X500Name("CN=Pixel Launcher");
        CertificateExtensions ext = new CertificateExtensions();
        ext.set("SubjectKeyIdentifier", new SubjectKeyIdentifierExtension(new KeyIdentifier(kp.getPublic()).getIdentifier()));
        X509CertInfo info = new X509CertInfo();
        info.set("version", new CertificateVersion(2));
        info.set("serialNumber", new CertificateSerialNumber(new Random().nextInt() & Integer.MAX_VALUE));
        info.set("algorithmID", new CertificateAlgorithmId(AlgorithmId.get(alg)));
        info.set("subject", new CertificateSubjectName(name));
        info.set("key", new CertificateX509Key(kp.getPublic()));
        info.set("validity", new CertificateValidity(from, to));
        info.set("issuer", new CertificateIssuerName(name));
        info.set("extensions", ext);
        X509CertImpl x = new X509CertImpl(info);
        x.sign(key, alg);
        cert = x;
        try (FileOutputStream o = new FileOutputStream(kf)) { o.write(key.getEncoded()); }
        try (FileOutputStream o = new FileOutputStream(cf)) { o.write(cert.getEncoded()); }
        // La clave privada solo la lee el launcher.
        kf.setReadable(false, false); kf.setReadable(true, true); kf.setWritable(false, false); kf.setWritable(true, true);
        loadedFromDisk = false;
    }

    // InputStream.readAllBytes exige API 33; el minSdk del launcher es menor.
    private static byte[] read(File f) throws Exception {
        try (FileInputStream in = new FileInputStream(f)) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[4096]; int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            return out.toByteArray();
        }
    }

    @NonNull @Override protected PrivateKey getPrivateKey() { return key; }
    @NonNull @Override protected Certificate getCertificate() { return cert; }
    @NonNull @Override protected String getDeviceName() { return "pixel-launcher"; }
}
