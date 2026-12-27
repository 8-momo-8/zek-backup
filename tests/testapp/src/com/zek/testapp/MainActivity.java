package com.zek.testapp;

import android.app.Activity;
import android.content.Context;
import android.content.SharedPreferences;
import android.os.Bundle;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;

import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

public class MainActivity extends Activity {
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        try {
            String stamp = "created " + System.currentTimeMillis() + "\n";
            try (FileOutputStream out = openFileOutput("zek-seed.txt", Context.MODE_PRIVATE)) {
                out.write(stamp.getBytes(StandardCharsets.UTF_8));
            }
            Context de = createDeviceProtectedStorageContext();
            try (FileOutputStream out = de.openFileOutput("zek-de-state.txt", Context.MODE_PRIVATE)) {
                out.write(("de " + System.currentTimeMillis() + "\n").getBytes(StandardCharsets.UTF_8));
            }
            KeyStore ks = KeyStore.getInstance("AndroidKeyStore");
            ks.load(null);
            String alias = "zek_test_key";
            if (!ks.containsAlias(alias)) {
                KeyGenerator kg = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
                kg.init(new KeyGenParameterSpec.Builder(alias,
                        KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                        .build());
                kg.generateKey();
            }
            SecretKey key = (SecretKey) ks.getKey(alias, null);
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, key);
            byte[] ct = c.doFinal("zek-keystore-secret".getBytes(StandardCharsets.UTF_8));
            SharedPreferences prefs = getSharedPreferences("zek_prefs", Context.MODE_PRIVATE);
            prefs.edit()
                .putString("encrypted", Base64.encodeToString(ct, Base64.NO_WRAP))
                .putString("iv", Base64.encodeToString(c.getIV(), Base64.NO_WRAP))
                .putString("hello", "zek-prefs")
                .apply();
        } catch (Throwable t) {
            // keep the activity simple; failure still leaves files for data tests
        }
        finish();
    }
}
